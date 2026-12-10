# Handover: Threshold XR shape plan (as of 28 November 2026)

The user asked for six stages, worked in order. Stages 1–5 are implemented locally. Stage 6 has a desktop build, CI definition, first-run checks and a signing and notarization script. The release still needs a Developer ID Application identity and an Apple notary profile. Nothing has been pushed.

## Current status

- The active stack is `native-foveation-candidate` with Monado `v25.1.0-2746-g4bdc82e50`. Its NotProton descriptors point at the managed composition and pinned x86_64 runtime. The activation receipt retains the previous configuration.
- The app registers external builds and installed releases as component versions. The 2746 composition passed its inventory check for all 30 files.
- The installed `notproton-26.3` launcher reads game presets and recording settings. Its prior script is saved in `Backups/NotProton/notproton-26.3-run-pkkavb_0/run` under app support. The matching reader is in the NotProton source checkout.
- The app has Monado service presets and a session recorder. Simulator restoration passed a byte-for-byte fixture test. A game launch and a headset recording still need hardware verification.
- The audited ad hoc desktop ZIP and first-run screenshot are under `~/Threshold XR/build/desktop-audited`. The 22-file ZIP passed the archive policy audit, extracted signature checks, and arm64 dependency inspection. The setup screenshot detected CrossOver, Rosetta, and the NotProton runner. The interactive flow awaits an unlocked session. GitHub Actions has not run against these unpushed changes.

The sections below record the original plan and Stage 2 baseline.

## Repositories and state

| Repo | Path | Branch | Latest relevant commits |
| --- | --- | --- | --- |
| Threshold XR app | `~/Threshold XR` | `main` | `0fc91fe` NotProton route + plugin installer; `70107f6` single data folder + migration; `5daa3e3` Steam Play route retired in docs |
| threshold-runtime | `~/Code/threshold-runtime` | `foveation-source-branches` | `8da4326` runtime side of shared packages; `f81a7ac` profiles from the new data folder |
| threshold-wine-xr (bridge) | `~/Code/threshold-wine-xr` | `notproton-integration` | `ed16a28` Talos doc + `tools/session_marks.py`; `f185c3d` `scripts/monado-sim.zsh`; `1e65595` data folder rename |
| KosmicKrisp | `~/Code/alyx-native/workspace/kk-runtime-profiles` | `integration/kk-implicit-runtime-profiles` | `0571f9e98cf` Codex's fixes (partial copies, occlusion, sample gradients) |
| Monado | `~/Code/monado-2/build/review/foveation-image-maps` | `integration/foveation-image-maps` | `4bdc82e50` (`v25.1.0-2746`) installed in `~/.local/monado-foveation` |

Uncommitted and not ours: the bridge repo has VKD3D/Vulkan work from 25 November in 16 files (`src/in_process/*`, `tools/prepare_notproton.py`, tests, two docs). threshold-runtime has two personal Quest import profiles (`profiles/quest-*.json`) left untracked on purpose. Ask before committing either.

## The six stages

1. **Tidy and decide. Done.**
   - One data folder: `~/Library/Application Support/Threshold XR`. `ThresholdXR` is a symlink to it (migrated on this Mac; the app's `SupportFolderMigration` does it at startup elsewhere).
   - NotProton is the Windows route. The macos-wine-xr Steam Play compatibility tool is retired in the docs and shown as legacy in the app.
   - Retired files are in `~/.Trash/threshold-retired-20261128`: old `maps-*` compositions, `~/.local/monado-psvr2*`, old LaunchAgent backups.
2. **Stack activation and rollback. Next; needs the user's yes.**
3. Compose the NotProton plugin from installed components, not build folders (`tools/prepare_notproton.py` logic moves behind the app). A developer build is registered as an external component version, not hot-swapped.
4. Per-game Windows setup: presets in the app's Steam section (graphics API, OpenVR, foveation) written to NotProton settings instead of long `NOTPROTON_ENV_…` launch options; check the installed NotProton for needed features (plugin `variants`, Windows `VR_OVERRIDE` fix, companions).
5. Monado service presets (Headset, Headset 120 Hz, Simulator, Developer) owned by the app with one backup scheme (`scripts/monado-sim.zsh` becomes a front end); a Record a Session action wrapping `tools/session_marks.py`, the KK diagnostic switches and the simulator.
6. End-user readiness: what is public vs private (mesa fork, threshold-runtime, threshold-foveation and SwiftXR are private), signing and notarization, CI for the app, CrossOver (paid) and Rosetta requirements in a first-run flow.

## Stage 2: what exists and what to build

Exists in the app:
- `LocalPackages` (`~/Library/Application Support/Threshold XR/LocalPackages`): hashed snapshots of local builds, with a CLI (`threshold-packages`) and UI (Components → Shared Builds). See `docs/shared-packages.md`.
- `selected-launch-stack.json` (`threshold-xr/launch-stack-1`, `Sources/ThresholdCore/Releases/LaunchStack.swift`): selects client paths for native profiles, including a `monado_service_snapshot`. It does not activate the service.
- `ReleaseInstaller` (GitHub release components) and `NotProtonPluginInstaller` (stores compositions under `Threshold XR/NotProton/<digest>` and relocates descriptors).

The gap: the service LaunchAgent (`~/Library/LaunchAgents/org.freedesktop.monado.service.plist`) still runs `~/.local/monado-foveation/bin/monado-service`, set by hand, and has drifted from the selected stack (selected tag `…2743`, installed `…2746`). The client-environment agent sets `XR_RUNTIME_JSON` to the same prefix. The installed NotProton plugin is `ThresholdXR/NotProton/maps-6d9cb7c-zink2-uevr3-frames1` (prepared by hand; its `launch-stack.json` and x86_64 client point at build folders).

Proposed activation (agreed in outline, not started): activating a stack in one step
1. points the service LaunchAgent at the stack's Monado package (through Monado's `monado-service-xpc-control install`, which preserves the agent's `EnvironmentVariables`), with a backup;
2. points the client-environment agent's `XR_RUNTIME_JSON` at the stack's runtime manifest;
3. installs the stack's NotProton composition, whose x86_64 Monado client must carry the same build tag (check both binaries' strings);
4. writes one receipt and keeps the previous one for rollback; on any failure, restore the previous state.
Only with user intent: it restarts the service. Never rewrite game prefixes or developer launch profiles. The app's design rules (README "Key decisions", `docs/design.md`) apply: the LaunchAgent is the source of truth for Monado settings, readiness checks must not start or stop the service, and service control uses `launchctl` in the user domain.

## Useful facts

- Build and test the app: `swift build --product threshold-xr`, `swift test` in `~/Threshold XR` (180 tests pass).
- threshold-runtime tests: `python3 -m pytest -q launch/test_threshold_run.py` and the `android/tools/test_*.py` files; `make -C android check`.
- KK x86_64 build: `ninja -C ~/Code/threshold-wine-xr-maps/build-notproton/kk-runtime-x86_64` with `PATH` including `~/Code/alyx-native/workspace/alyx-mesa-py314/bin` and `~/Code/threshold-runtime/build/mesa-quest-gles-kk/src/{compiler/clc,compiler/spirv,kosmickrisp/compiler}`.
- Monado client and service build tags must match exactly or Windows XR apps cannot connect.
- Simulated headset for unattended tests: `scripts/monado-sim.zsh on [--rotate] [--pitch -35]` / `off` / `status` in the bridge repo; restores the real agent byte for byte.
- Talos foveation history and test tooling: `docs/talos-foveation.md` in the bridge repo.
- The user approves deletions; move to the Trash rather than deleting. Other agents (Codex) also work in these repos: check `git status` before editing and stage only your own hunks.
