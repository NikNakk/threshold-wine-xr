# Foveated rendering in The Talos Principle VR

The Talos Principle VR (Steam 552440) is a Vulkan game that reaches OpenXR through xrizer, and it is the main test of foveation for Vulkan games under [NotProton](notproton.md#foveated-rendering). Its eye targets are single-sample, so it needs the **Single-sample eye targets** row (`KK_IMPLICIT_SINGLE=1`). This page records what was broken, what has been fixed, what is still open, and the tools used to find it. State as of 24 November 2026.

## How foveation reaches Talos

1. The bridge applies an angular profile (for example `0.25,7,18`) to each swapchain (`xrUpdateSwapchainFB`) and asks the runtime for eye-tracked foveation.
2. Monado, from each eye-tracking sample, publishes a per-eye profile on every swapchain image the game acquires, through threshold-foveation. Its log reports every five seconds whether the maps follow the eyes (`Image maps gaze ... N maps off centre`).
3. KosmicKrisp (`KK_IMPLICIT_FDM=auto`) reads that profile and draws the game's eye-sized targets (2800x2856 on the PS VR2) with a Metal rasterization rate map: the scene is stored squeezed into the top-left of each image, at full detail where you look and down to a quarter outside it.
4. Every shader read of a foveated image is translated from screen position to stored position through that image's own map, and every fragment position is translated back from stored to screen position through the pass's map. Copies out of a foveated image go through an unwarp (a render pass that reads through the map), so ordinary images always hold the normal layout.

Talos draws a lot in screen space: water and distortion read a copy of the scene at the pixel's screen position, soft effects read linear depth there, and lit surfaces read a screen-space shadow mask. All of these depend on step 4.

## Fixed

| Symptom | Cause | Fix |
| --- | --- | --- |
| Foveation never followed gaze (the sharp area stayed centred) | Monado's map lookup returned the gaze centre only when diagnostics were on, so the profiles it published were always centred | Monado `5dbe0dbaa` (`integration/foveation-image-maps`) |
| Water a shiny mirror of the colonnade; close portal showing a blocky wall; temple shadows wrong; all moving with gaze | KosmicKrisp's pass setup set the pass's rate parameters for the implicit map, then the threshold-foveation branch (no explicit density map, so the runtime source) called `kk_metal_foveation_setup`, which returns none without `KK_METAL_FOVEATION`, and overwrote them. Shaders then never translated `gl_FragCoord`, so every screen-space read landed at the stored position | KosmicKrisp `770a83a8aad` (`integration/kk-implicit-runtime-profiles`): the runtime map is set up only for a pass with no map of its own |
| Force-field hit shows displaced scene fragments | Mark 1 of the 22:24 headset run confirmed a 633×1382 HDR scene copy with logical offsets (2167,1474). The raw copy used those offsets in the physical layout. The distortion shader read the result as a foveated image. | The staged driver translates level-0 subregions between same-format mapped colour images. It reads through the source map, draws through the destination map, and preserves the contents outside the region. Verified on the GPU with Talos's HDR format. Headset confirmation remains open. |

The NotProton bridge session also added frame boundaries from the runtime (Monado `d12d1652c`, KosmicKrisp `12b86ad35e0`): KosmicKrisp takes a new profile only between the application's frames.

None of these commits is pushed.

## Still open

- **World geometry flickers with 2× MSAA.** The 22:56 headset run reproduced it after starting directly at 2× MSAA with KosmicKrisp's rasterization maps disabled. Setting `ren_bOcclusionCulling = 0` stopped the flicker. An x86_64 Vulkan probe reproduced false zero results when an active occlusion query crossed a barrier that splits the Metal encoder at 2×. A split could also discard part of a precise sample count. KosmicKrisp now accumulates visibility in the restarted encoder when a query is still active. The staged build passed the probe at 1×, 2× and 4×, including Talos's query pool sizes. Confirm in the headset with `ren_bOcclusionCulling = 1` and 2× MSAA. Optionally set `NOTPROTON_ENV_KK_OCCLUSION_SPLIT_TRACE=1` before `%command%` to log when Talos hits this path.
- **Occlusion query pools exceed Metal's visibility buffer.** Talos creates four occlusion pools of 16384 queries. That is twice the 32768 visibility slots KosmicKrisp can bind. KosmicKrisp now gives a query its slot on first begin, so only queries Talos uses hold one, and results stay exact in every pool while they fit. A query that begins after the slots run out reports visible, with one `visibility buffer full` warning in the log. `tests/native/talos_query_pools.c` and `tests/native/talos_query_draws.c` cover this on a native KosmicKrisp build.
- **Portals at mid and far distance.** The atlas read in `FS-075cf6d8` uses interpolated mesh UVs and implicit LOD. A fragment quad in a quarter-rate region covers four screen pixels per physical pixel on that axis. The original driver uses that larger footprint for mip selection, which can make the texture sample pick up neighbouring atlas entries. A global `--lod-bias -2` improved the portal in the headset. The local KosmicKrisp build now has an opt-in correction, below. Its effect on the portal in the headset remains to be checked.
- **The jammer seen from a distance.** Marks 2–4 of the 22:24 run show the jammer at different distances. The draw `FS-9871c306` samples the full-size lighting image at set 1 binding 2. Its producer, `FS-bd1d0c77`, samples Talos's mipmapped format-76 depth image to reconstruct position. Both reads carry a rate map. The marked windows also contain distortion draws that read the HDR copy from mark 1. In mark 3, `FS-a70b1e90` reads that copy and draws with a narrow viewport inside a full-size render area. Recheck the jammer after the copy fix to see which symptoms persist.
- **Frame rate falling over a run** (for example 53 to 17 fps over eight minutes, with no thermal warning). It was seen before any of this work, also without foveation, so it is probably separate.

### Comparing the portal fix and the prototype

The current x86_64 test driver is staged in the local NotProton composition. To test the correction, add `NOTPROTON_ENV_KK_IMPLICIT_SAMPLE_GRADIENTS=1` before `%command%`. Compare the same portal and distance with the option on and off while moving gaze across it. Start both runs without the `lodbias` or `lod0` recording overrides.

KosmicKrisp measures how far neighbouring fragments move in screen space through the current pass's map. It scales the X and Y texture gradients independently and uses them for implicit 2D samples in fragment shaders. It includes the existing sampler and shader bias in those gradients and keeps explicit LOD operations. A Vulkan probe on the M5, using a different colour in each mip, reproduced the uncorrected jump from mip 0 to mip 2. The correction restored mip 0 in regions reduced on either axis or both. The probe also passed with maps disabled and with explicit LOD and bias. It used a supplied profile so it could exercise the driver without a headset.

The pre-threshold prototype is in the KosmicKrisp branch's history at `4a95ba377d4`. The old Talos launcher (`~/Code/macos-wine-xr/scripts/steam-play-game-settings.zsh`) also enabled half-size targets with `KK_IMPLICIT_HALF=1`. The current NotProton capture leaves the 1400×1428 HDR downsample (`FS-0c4e2621`) ordinary. To match the prototype's half-size setting, compare a separate run with `NOTPROTON_ENV_KK_IMPLICIT_HALF=1` before `%command%`. Keep the gradient option and gaze profile fixed for that comparison.

### Force-field scene copy

In the 22:24 run, the transfer at line 57864 of `wineopenxr.log` copies `0x7fbcb4cf4000` into `0x7fbcb4cfd600`. Mark 1's distortion draw `FS-57ba3344` reads that destination and the format-76 depth image. The same HDR pair also receives a full 2800×2856 copy later in the run. The previous headset capture showed seams in the unwarped copy while the main scene target looked coherent.

An x86_64 Vulkan probe on the M5 copied an offset rectangle between images using different gaze maps and sampled the result at an offset from `gl_FragCoord`. With Talos's `VK_FORMAT_R16G16B16A16_SFLOAT`, the old build returned black or mismatched samples inside and outside the copied rectangle. The patched build returned the expected source inside and the original destination outside, both with and without the gradient option. The whole-image and mip-selection probes also passed.

The partial-copy fix is active automatically in the staged build. A recording should show `translated (subregion)` for the force-field copy and `as stored (whole image)` for the full copy.

The latest clean headset run started at 2× MSAA, logged a translated HDR subregion copy and exited normally after 449 seconds. Its game log shows `ren_bOcclusionCulling = 0`, so the encoder-split query fix still needs an in-game check with culling enabled. The Vulkan query probe exercises that driver fix without a game setting.

### Native Metal resolve trial

With foveation enabled, add `NOTPROTON_ENV_KK_NATIVE_FULL_RESOLVE=1` before `%command%` to try the staged native resolve. The log prints `Metal native full-image resolve in use` when it first takes that path. Partial resolves and unmapped images use the shader path.

The clean headset run used the default resolve path. The Nov 25 00:09 run confirmed the native path on two mapped 2800×2856 HDR destinations after switching to 2× MSAA. The headset showed dark stripes outside the fovea. The marked capture shows faint vertical banding at the water's edge, also visible in the full HDR resolve target dump. The full-frame M5 probe returned byte-identical output for the native and shader paths at 2800×2856 and 2×, so it did not reproduce the Talos artefact. Keep the shader resolve for normal play while comparing the same scene at 2× with the native option off.

For eligible full-image resolves, KosmicKrisp loads the multisampled image into a short Metal render pass and uses Metal's store-and-resolve action. It preserves the multisampled source for later use and carries the source's map to the resolved image. The game's render pass has already ended by this point. A resolve fused into that pass would also avoid reloading the MSAA image.

On the M5, median GPU time per full-image resolve of mapped 2800×2856 HDR targets was 0.248 ms with the shader and 0.203 ms with the native path at 2×. At 4× it was 0.394 ms and 0.312 ms. These are isolated resolve timings. The native path was slower without foveation in the initial probe. Pixel tests verified distinct samples were averaged correctly at both counts, a subsequent shader resolve could still read the multisampled source, and partial resolves preserved pixels outside the rectangle. Headset and whole-frame timing checks remain open.

To check whether the producer can resolve while its samples are still on tile, add `NOTPROTON_ENV_KK_TRACE_RESOLVE_ORDER=1` before `%command%` on a Talos launch with 2× MSAA and foveation enabled. The `kk-resolve-order` lines in `wineopenxr.log` record the first 24 mapped resolves, the commands back to the nearest pass end in the same command buffer (up to 16), and any image barriers along the way. Use a separate run for timing because tracing also records Vulkan commands in one-time-submit buffers.

## Ruled out

These looked likely and were checked, so they need not be checked again:

- Descriptors losing their maps. Only KosmicKrisp's own mip generation writes descriptors without maps, on purpose (it copies the foveated layout into each mip level). Lines for set 0 in the mark logs are not read by these shaders: they read set 1 only (root offset 936).
- Full-image copies losing the map in the GPU probe. The Talos capture also shows copies into ordinary images going through the unwarp and blits into different images translating the layout (`kk-fovop`).
- A race between the unwarp and the copy that reads it. Talos copies its HDR target once per frame; barriers added for this did not fix the headset and were reverted (KosmicKrisp `6a82d1579df`).
- Mip selection for the water (`--lod0` made no difference).
- Excluding the linear-depth format (76) from foveation: it shares a pass with the depth buffer and the HDR target, so the whole scene goes unfoveated, which says nothing.

## Recording a session

`tools/session_marks.py` marks moments in a headset run and records what was drawn at each. It uses Monado's session recorder, which runs when the game's environment has `XRT_SESSION_RECORD_DIR`, so the game's launch options need

```
NOTPROTON_ENV_XRT_SESSION_RECORD_DIR=/Users/<you>/Code/threshold-captures/session
```

before `%command%`, beside the usual foveation settings. Then run

```bash
python3 tools/session_marks.py --launch
```

which moves any previous recording aside, starts the game through Steam, and waits. Press Enter, or hold both thumbsticks for 0.8 s in the headset, to mark a moment. `q` then Enter ends it and writes `marks.md` in the folder. For each mark the folder holds:

- `mark_<n>.ppm` (and `.png`): the next frame Monado composited.
- In `marks.md`: every fragment shader drawn in the half second after the mark, what it drew into, and each texture it sampled, with whether that texture is foveated and the serial of the map it carries.
- `dumps/`: those images as they were at the start of the next command buffer, as `.ppm` and raw `.bin`, foveated images also unwarped (`_unwarped`), and the first copy into a sampled image right after it was made (`_aftercopy`). About 0.8 GB per mark.
- `msl/`: the MSL of every shader KosmicKrisp compiled or loaded.
- `session.jsonl`: Monado's head and controller recording.

Options that change the run, each a file KosmicKrisp reads in the folder at launch:

| Option | File | Effect |
| --- | --- | --- |
| `--no-foveation` | `nomap` | Passes render without maps: the baseline to compare against |
| `--lod-bias N` | `lodbias` | Adds N to the LOD bias of every texture read |
| `--lod0` | `lod0` | Foveatable images sample their first mip level |
| `--exclude-format N` | `nofoveate-formats` | Images of VkFormat N are never foveated |
| `--watch-resource ID` | `watch-resources` | Names, traces and dumps the image behind a sampled view id (hex, as the mark logs print it) |

A `trace` file in the folder turns on KosmicKrisp's operation trace (each distinct copy, blit, resolve and pass, once).

### Logs

With `XRT_SESSION_RECORD_DIR` set, the game's `compatdata/552440/wineopenxr.log` also carries:

| Prefix | What it reports |
| --- | --- |
| `kk-mark <n>:` | The mark window's draws, as in `marks.md`, including the pass's and the target's rate parameter addresses |
| `kk-fovop` | Each distinct transfer out of a foveated image and the path it took (unwarped, translated, raw into itself) |
| `kk-copy` | Source and destination offsets and extent for each distinct copy path. Copies between foveated images distinguish whole-image copies from subregions. |
| `kk-vp` | Draws into a foveated image whose viewport or render area does not cover the image |
| `kk-unwarp` | Each distinct source, command buffer and destination of an unwarp |
| `kk-desc` | Descriptors of foveatable images written without a map, and where from |
| `kk-dump` | Image dumps recorded and written |

Monado's own `Image maps gaze` line appears every five seconds whenever image maps are active.

## Testing without the headset

Monado's simulated headset runs in a desktop window with no one wearing anything, so the menu's courtyard (water included) can be tested unattended. `scripts/monado-sim.zsh` switches the service to it and back:

```bash
scripts/monado-sim.zsh on --rotate --pitch -35
```

```bash
scripts/monado-sim.zsh off
```

The first `on` keeps a copy of the service's launch agent (`~/Library/Application Support/Threshold XR/monado-service.real.plist`); `off` puts it back and deletes the copy, and `status` shows which is live. `on` sets a 4000x2040 display (`--size`), simulated eye gaze, no forced refresh rate (a desktop display cannot run at 90 Hz) and no exit on display loss, then reloads the service. The head turns once every 25 s with `--rotate`, tilts with `--pitch` (negative looks down; `-35` looks at the pool) and otherwise holds still facing `--yaw`. These need Monado `4bdc82e50` or later. Reloading stops a running service, so quit the game first. Talos's launch options stay as they are.

Talos draws the water only while the view moves, and what a mark catches depends on timing, so compare runs by eye with care. Marks can be made by creating `mark-request` in the recording folder.

Screen recording of the simulator's window needs macOS Screen Recording permission for the process taking it; the mark frames and dumps do not.

## Components

| Piece | Repository and branch | State |
| --- | --- | --- |
| KosmicKrisp | `integration/kk-implicit-runtime-profiles` (worktree `~/Code/alyx-native/workspace/kk-runtime-profiles`), `fa34b8b289a` plus local gradient, copy, visibility-query and native resolve changes | Built in `~/Code/threshold-wine-xr-maps/build-notproton/kk-runtime-x86_64` and staged in the local plugin composition. The previous driver is beside it with the suffix `.before-native-resolve`. |
| Monado | `integration/foveation-image-maps`, through `4bdc82e50` (`v25.1.0-2746`) | Service in `~/.local/monado-foveation`, x86_64 client in `build-notproton/monado-image-maps-x86_64`; not pushed |
| Session tool | `tools/session_marks.py` in this repository | Included in the bridge repository |

Everything diagnostic in KosmicKrisp does nothing unless `XRT_SESSION_RECORD_DIR` (or `KK_CAPTURE_TRIGGER_FILE`) is set and the corresponding file is present.
