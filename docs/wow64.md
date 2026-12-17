# Win32 xrizer for Threshold XR

Experimental isolated test kit for an i386 Windows game under 64-bit Wine.
The included Wine Unix modules require matching native Threshold components.
Use a dedicated runner copy. Replacing wineopenxr.so in a shared runner
would also affect its 64-bit games.

## Run the packaged FEX test

From the unpacked kit, supply four existing paths in this order.

```sh
zsh test-win32.zsh "$FEX_CROSSOVER" "$THRESHOLD_COMPOSITION" \
    "$MONADO_COMPONENT" "$HL2VR/bin/openvr_api.dll"
```

* CrossOver is a NotProton FEX runner with Threshold bridge, DXMT and Vulkan
  layer variants applied. Tested with 27.0.0.41428-fex on Apple M5.
* The composition contains kosmickrisp-arm64/icd and vulkan-layer.
* The Monado component contains macos-arm64 and macos-x86_64.
  Tested with ci-e7c65beed052.
* The game provides its original Win32 OpenVR loader. No game files,
  CrossOver, Monado, KosmicKrisp or native DXMT are bundled.

Run as the logged-in macOS user on an APFS volume. The test copies the runner
and loader to a new temporary directory, creates a fresh prefix, registers
the 32-bit runtime there and runs two probes with a simulated headset.
A private launchd service runs for the probes and is unloaded on exit.
The printed temporary directory retains the runner, prefix and logs for
inspection. It can be removed after the processes exit.

With a Win32-enabled NotProton composition, the test uses the composition's
DLLs, stages its System32 files, runs the registration hook twice and checks
both registry views. The legacy kit fallback registers only the 32-bit view.
See [NotProton setup](notproton.md#win32-openxr) for normal game launches.

Expect two PASS lines. frames.exe submits eight stereo D3D11 frames.
vkframes.exe switches from D3D11 to Vulkan, queries the GPU and submits
eight stereo frames through the Metal interop layer. These checks cover
initialization, submission and shutdown. They do not check pixel output,
Steam authentication, HL2's D3D9 renderer, controller input or headset timing.

## Layout

VR_OVERRIDE points to the Windows directory above bin/vrclient.dll.
The Win32 Khronos loader belongs beside the executable or in SysWOW64.
The 32-bit registry view of HKLM\Software\Khronos\OpenXR\1 uses
ActiveRuntime C:\wineopenxr32.json. Its library_path resolves to the
Win32 wineopenxr.dll in SysWOW64. Leave System32 and the 64-bit view alone.
The same prefix needs the supplied Win32 DXMT DLLs for xrizer startup.

For FEX the test uses the runner's aarch64-unix OpenXR loader and winemetal.so.
For x86_64 Wine use the x86_64-unix pair with matching native DXMT,
the x86_64 Monado manifest and x86_64 KosmicKrisp ICD. Both paths need
VK_LAYER_TXR_metal_interop for Vulkan. The bridge supports a single active
session, projection and quad layers, D3D11 and XR_KHR_vulkan_enable.
Vulkan release waits for queue idle. Performance tuning remains open.

## Rebuild from threshold-wine-xr

Start with the same SDK variables as scripts/build-in-process-gate.zsh.
Set MWXR_WINE_RUNTIME_ARM64 to the FEX CrossOver root and
MWXR_NATIVE_LOADER_ARM64 to the arm64 libopenxr_loader.dylib.
Use the xrizer source patch and build notes in xrizer/ to prepare
dist/xrizer-win32. Build DXMT with its build-win32.txt Meson cross file,
wine_install_path set to the Wine SDK and an absolute installation prefix.
Set DXMT_WIN32_STAGE to that prefix. Tested with DXMT 245da34.

```sh
zsh scripts/build-wow64.zsh
zsh scripts/package-win32.zsh dist/new-win32-kit
```

The generator derives i386 argument layouts from the generated Wine headers.
Guest pointers are 32-bit. XR handles and Metal object values remain 64-bit.
The Unix module converts nested arrays, events and composition layers before
calling the native runtime. The PE side owns the guest graphics resources.

## CI stack archives

The normal Windows x86_64 archives carry the companion Win32 files.
DXMT and the bridge use i386-windows. xrizer uses bin/vrclient.dll.
Both native bridge modules export the Wine and WoW64 dispatch tables.
The standalone test kit layout above differs from these component archives.
For a dedicated prefix, copy i386-windows/openxr_loader.dll to SysWOW64
and register a separate Win32 manifest with the 32-bit registry view.
The existing 64-bit plugin registration alone does not configure this.
