# NotProton (macOS Steam with CrossOver)

[NotProton](https://github.com/NotProtonNot/NotProton) runs Windows games from the macOS Steam client on CrossOver. In this setup NotProton owns Steam, the CrossOver runner and each game's prefix. The bridge adds only XR, through NotProton's own extension points:

| Piece | NotProton mechanism | Lands in |
| --- | --- | --- |
| `wineopenxr.dll`, `wineopenxr.so`, the x86_64 Khronos loader | runner variant `threshold-xr-bridge` | the runner's `lib/wine/x86_64-{windows,unix}` |
| DXMT with the native interop interfaces | runner variant `threshold-xr-dxmt` | the runner's `lib/dxmt` |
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

In Steam, open the game's **Properties → Compatibility**, choose the NotProton tool, then in its Developer section:

1. Pick **Threshold XR bridge** under *OpenXR bridge* and **Threshold XR DXMT** under *DXMT*.
2. Choose DXMT as the graphics backend.
3. Turn on **OpenXR (Threshold XR)**, and **OpenVR through xrizer** for an OpenVR game.

Start the native runtime (for example the Monado service) before launching. NotProton cannot yet tie a plugin to a variant. If you turn on the plugin without choosing the variant, the game starts with no OpenXR runtime.

## Limitations

- **32-bit games.** `winemetal.so` serves both architectures' `winemetal.dll`, so the DXMT variant never leaves CrossOver's 32-bit DXMT beside it. With a `dxmt/windows-i386` artifact in the stack, its DLLs replace CrossOver's. Without one, the variant removes CrossOver's 32-bit DXMT DLLs, and 32-bit programs, such as launchers, use Wine's own D3D11. The bridge itself is 64-bit only: a 32-bit VR game has no OpenXR runtime.
- **UEVR.** NotProton cannot start a companion process yet, so UEVR is injected from outside the game; see [UEVR](uevr.md#with-notproton).
- **D3D11 only for now.** The Vulkan/KosmicKrisp path needs Wine changes that expose native Metal objects. Those would replace files Wine ships, so they would need a build-pinned variant of their own; they are not included yet.
- **No OpenVR path registry.** The standalone OpenVR launcher also writes `openvrpaths.vrpath` into the prefix. A plugin cannot write that file, so the NotProton path relies on `VR_OVERRIDE` alone. This is untested.
- **No host OpenVR path file.** NotProton's Steam helper keeps Proton's OpenVR setup. If `~/.config/openvr/openvrpaths.vrpath` (or `VR_PATHREG_OVERRIDE`'s file) exists on the Mac, the helper takes `VR_OVERRIDE` to be a host runtime. It then clears it and points the prefix at `C:\vrclient`, so xrizer is not loaded. With no such file, the helper deletes the prefix's path file and leaves `VR_OVERRIDE` alone.
- **Not yet validated** with a real Steam launch or headset. Only the generated descriptors have been checked, with NotProton's launch-side reader.
