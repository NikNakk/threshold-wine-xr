# UEVR

[UEVR](https://github.com/praydog/UEVR) turns flat Unreal Engine 4/5 games into VR games by loading its DLLs into the running game. On Windows its .NET frontend does the loading. Here a small Win64 program, `mwxr-uevr-inject.exe`, does it instead. UEVR's OpenXR then goes through the prefix's OpenXR runtime, which is the bridge and then the native runtime, like any other OpenXR game.

UEVR itself is not included. Download a release from [UEVR's nightlies](https://github.com/praydog/UEVR-nightly) and unpack it into a folder of your own.

Loading DLLs into another process is what anti-cheat systems look for. Use UEVR only with single-player games, never one with online anti-cheat: the game or its service may flag or ban the account.

## Build

Install the Win64 MinGW compiler (`x86_64-w64-mingw32-gcc`) and run this from the bridge checkout.

```zsh
./scripts/build-uevr-injector.zsh   # build-in-process/uevr/mwxr-uevr-inject.exe and mwxr-uevr-exit-guard.dll
```

Bridge releases also carry both files, in the `windows-x86_64` package's `uevr` folder.

## What the injector does

It waits for the game's process and its first visible window, waits a further delay, and writes `Frontend_RequestedRuntime` into the game's UEVR config (`%APPDATA%\UnrealVRMod\<exe name>\config.txt`). It then loads into the game, in this order, the frontend's order: the exit guard, optionally `UEVRPluginNullifier.dll`, the runtime DLL, and `UEVRBackend.dll`. UEVR's menu opens with Insert.

Each setting is a command-line option or an environment variable:

| Option | Variable | Default |
| --- | --- | --- |
| `--dir` | `MWXR_UEVR_DIR` | required: the UEVR release folder |
| `--exe` | `MWXR_UEVR_EXE` | the first process whose exe is under `Binaries\Win64`, which skips bootstrap exes and crash reporters |
| `--runtime` | `MWXR_UEVR_RUNTIME` | `openxr`; `openvr` uses UEVR's OpenVR path through xrizer |
| `--delay` | `MWXR_UEVR_DELAY` | 5 seconds after the window appears |
| `--timeout` | `MWXR_UEVR_TIMEOUT` | 300 seconds |
| `--nullify-plugins` | `MWXR_UEVR_NULLIFY=1` | off |
| `--exit-guard` | `MWXR_UEVR_EXIT_GUARD` | `mwxr-uevr-exit-guard.dll` beside the injector; `0` leaves it out |

Paths may be Windows paths or absolute Unix paths, which are read as `Z:` paths.

## The exit guard

Games running UEVR commonly crash on quit: the engine's allocator frees memory UEVR allocated, finds no pool for it and reads address 0x2. The guard skips that one shape of fault inside Unreal's `Free` and lets the block leak. It ends the process quietly on any other access violation while the game is exiting or has no visible window. During play nothing else changes. Set `MWXR_UEVR_GUARD_LOG` to a Windows path in the game's environment to log what the guard sees.

## With NotProton

A NotProton with plugin companions (see [NotProton issue #318](https://github.com/NotProtonNot/NotProton/issues/318)) can start the injector itself. Prepare the plugin with `--uevr-injector build-in-process/uevr --uevr-dir ~/Windows/uevr/current` (see [NotProton](notproton.md)) and switch on the game's **UEVR** row, under the OpenXR row; **UEVR runtime** picks OpenXR or OpenVR. NotProton's steam.exe starts the injector once the game is running and stops it when the game exits; its output goes to `notproton-companions.log` in the game's compatdata folder. The row also passes `MWXR_UEVR_PROFILES` (default `~/Windows/uevr/profiles`, `--uevr-profiles` to change it): in a prefix with no `UnrealVRMod` folder yet, the injector links it to the shared profiles. Wine keeps that link as its own reparse point, a folder named `UnrealVRMod?` that only Windows programs follow, and `notproton-uevr.zsh` leaves it alone. A prefix that already has its own `UnrealVRMod` folder keeps it; `notproton-uevr.zsh` moves those settings into the shared folder.

Without that, the injector is run from outside the game, in its prefix. The simplest way is the game's Steam launch options:

```text
MWXR_UEVR=1 /path/to/threshold-wine-xr/scripts/notproton-uevr-launch.zsh %command%
```

UEVR comes from `MWXR_UEVR_DIR` (default `~/Windows/uevr/current`, as for the in-process wrapper), and each prefix's `UnrealVRMod` folder links to the shared profiles in `MWXR_UEVR_PROFILES` (default `~/Windows/uevr/profiles`); settings already in a prefix move there, and where both have a game the shared folder wins. NotProton runs launch options through `/bin/sh`, so the wrapper receives the compat tool's command. It runs it unchanged and, for the game's own launch only, waits in the background (up to `MWXR_UEVR_START_TIMEOUT`, 180 s) for the game's wineserver, then runs `notproton-uevr.zsh` for it. Its progress goes to `uevr-launch.log` in the game's compatdata folder. Other `MWXR_UEVR_*` settings can go in the launch options too.

To inject by hand instead, after pressing Play:

```zsh
MWXR_UEVR_DIR="$HOME/UEVR/current" ./scripts/notproton-uevr.zsh APPID
```

The helper finds the game's NotProton prefix in your Steam libraries. It connects to the wineserver the game is already using, through the base runner of the same CrossOver build (`MWXR_NOTPROTON_BUILD`, default `26.3.0.39832`) and the msync setting NotProton recorded for the launch. It refuses to run when the game is not running, rather than starting a wineserver of its own in the game's prefix. The injector's output goes to `uevr.log` in the game's compatdata folder. Turn on the OpenXR plugin for the game as described in [NotProton](notproton.md). The runtime DLL UEVR loads is the Khronos loader, which follows the plugin's `XR_RUNTIME_JSON`.

## Requirements in the bridge and DXMT

- **DXMT:** UEVR finds `IDXGISwapChain`'s methods by creating a throwaway swapchain on `GetDesktopWindow()`. The DXMT fork builds such a swapchain on a hidden window of the calling process instead of refusing it, because under Wine the desktop window belongs to another process. It ships with the DXMT variant.
- **Bridge:** UEVR sends quad layers (its menu and the game's UI) with its projection layer. `xrEndFrame` passes up to 16 projection and quad layers.

## Limits

- D3D11 games only. UEVR's D3D12 hook needs a D3D12 device.
- UEVR's settings are changed from its in-game menu. Its frontend's profile import is not available; unpack a community profile into the game's `UnrealVRMod\<exe name>` folder in the prefix.
- Checked under CrossOver 26.3's Wine with a stand-in game and stand-in UEVR DLLs: finding the game, writing the config and loading each DLL. Not yet checked with a real Unreal game under NotProton.
