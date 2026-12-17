#!/bin/zsh
# SPDX-License-Identifier: LGPL-2.1-or-later
set -euo pipefail
if (( $# != 4 )); then
 print -u2 'Usage: test-win32.zsh CrossOver Threshold-composition monado-component openvr_api.dll'
 exit 2
fi
bundle=${MWXR_TEST_BUNDLE:-${0:A:h}}
runner=${1:A}
R=${2:A}/
monado=${3:A}
api=${4:A}
[[ -f "$api" && -f "$R/kosmickrisp-arm64/icd/kosmickrisp_arm64.json" && -x "$monado/macos-arm64/bin/monado-service" ]] || exit 2
work=$(mktemp -d /private/tmp/txr32.XXXXXX)
print "Test files and logs in $work"
export CX_ROOT="$work/runner" CX_HOME="$work/cx" WINEPREFIX="$work/prefix"
export U="$CX_ROOT/lib/wine/aarch64-unix"
export WINELOADER="$U/wine.app/Contents/MacOS/wine" WINESERVER="$CX_ROOT/bin/wineserver-arm64" WINEDLLPATH="$CX_ROOT/lib/wine/x86_64-windows:$U"
export MWXR_NATIVE_RUNTIME_JSON_ARM64="$monado/macos-arm64/share/openxr/1/openxr_monado.json"
export WINEDLLOVERRIDES='mscoree=;mshtml=;winemenubuilder.exe=d;winedbg.exe=d' WINEDEBUG=-all

export MWXR_NATIVE_RUNTIME_JSON="$monado/macos-x86_64/share/openxr/1/openxr_monado.json"
unset XR_RUNTIME_JSON
mkdir "$CX_HOME" "$work/bin"
cp -cR "$runner" "$CX_ROOT"
# Reject links that would write outside the disposable runner.
stage() {
 local target=$1 item
 shift
 [[ ${target:A} == "$work"/* && -d $target ]] || exit 2
 for item in "$@"; do
  [[ ! -L "$target/${item:t}" ]] || exit 2
  cp "$item" "$target/"
 done
}
hook="$R/notproton/win32/register.sh"
if [[ -x "$hook" ]]; then
 stage "$CX_ROOT/lib/wine/i386-windows" "$R"/variants/{bridge,dxmt}/i386-windows/*.dll
 stage "$U" "$R"/variants/{bridge,dxmt,vulkan-layer}/aarch64-unix/*
 cp "$R/openvr/bin/vrclient.dll" "$work/bin/"
else
 stage "$CX_ROOT/lib/wine/i386-windows" "$bundle"/i386-windows/*.dll
 stage "$U" "$bundle/aarch64-unix/wineopenxr.so" "$CX_ROOT"/lib/dxmt/aarch64-unix/{winemetal.so,libthreshold_foveation.1.dylib}
 cp "$bundle/xrizer/bin/vrclient.dll" "$work/bin/"
 cp "$bundle/xrizer/loader/openxr_loader.dll" "$work/"
fi
cp "$bundle"/verification/*.exe "$work/"
cp "$api" "$work/openvr_api.dll"
cd "$work"
"$WINELOADER" wineboot -u >boot.log 2>&1
if [[ -x "$hook" ]]; then
 stage "$WINEPREFIX/drive_c/windows/syswow64" "$R"/variants/{bridge,dxmt}/i386-windows/*.dll
 stage "$WINEPREFIX/drive_c/windows/system32" "$R"/stage/* "$R/variants/bridge/aarch64-windows/wineopenxr.dll"
 export XR_RUNTIME_JSON='C:\windows\system32\wineopenxr64.json'
 "$hook" prelaunch frames.exe >registry.log 2>&1
 "$hook" prelaunch frames.exe >repeat.log 2>&1
 for bits in 32 64; do
  "$WINELOADER" reg query 'HKLM\Software\Khronos\OpenXR\1' /v ActiveRuntime "/reg:$bits" | grep -i "wineopenxr$bits.json"
 done
else
 stage "$WINEPREFIX/drive_c/windows/syswow64" "$bundle"/i386-windows/*.dll
 cp "$bundle/wineopenxr32.json" "$WINEPREFIX/drive_c/"
 "$WINELOADER" reg add 'HKLM\Software\Khronos\OpenXR\1' /v ActiveRuntime /t REG_SZ /d 'C:\wineopenxr32.json' /reg:32 /f >registry.log 2>&1
fi
export XDG_RUNTIME_DIR="$work" XRT_MACOS_METAL_IPC_SERVICE_NAME=org.threshold.test.win32.$$
export XRT_MACOS_CLIENT_COMPOSITOR=0
python3 - "$monado/macos-arm64/bin/monado-service" <<'PY'
import os,sys,plistlib
from pathlib import Path
rt=Path(os.environ['XDG_RUNTIME_DIR'])
env={k:os.environ[k] for k in ('XDG_RUNTIME_DIR','XRT_MACOS_METAL_IPC_SERVICE_NAME','XRT_MACOS_CLIENT_COMPOSITOR')}
env.update(XDG_CONFIG_HOME=str(rt),XRT_NO_STDIN='1',SIMULATED_ENABLE='1',XRT_COMPOSITOR_NULL='0',XRT_COMPOSITOR_FORCE_DEBUG_IMAGE='1',XRT_MACOS_PREVENT_DISPLAY_SLEEP='0',XRT_MACOS_EXIT_ON_DISPLAY_LOSS='0')
label=env['XRT_MACOS_METAL_IPC_SERVICE_NAME']
(rt/'test.plist').write_bytes(plistlib.dumps(dict(Label=label,ProgramArguments=[sys.argv[1]],MachServices={label:True},EnvironmentVariables=env,RunAtLoad=True,StandardErrorPath=str(rt/'service.log'),StandardOutPath=str(rt/'service.log'))))
PY
launchctl bootstrap gui/$UID "$XDG_RUNTIME_DIR/test.plist" || exit 1
trap 'launchctl bootout gui/$UID "$XDG_RUNTIME_DIR/test.plist"' EXIT
for n in {1..150}; do [[ -S "$XDG_RUNTIME_DIR/monado_comp_ipc" ]] && break; sleep 0.05; done
[[ -S "$XDG_RUNTIME_DIR/monado_comp_ipc" ]] || { tail -12 "$XDG_RUNTIME_DIR/service.log"; exit 1; }

export VK_DRIVER_FILES="${R}kosmickrisp-arm64/icd/kosmickrisp_arm64.json" VK_ADD_LAYER_PATH="${R}vulkan-layer" VK_INSTANCE_LAYERS=VK_LAYER_TXR_metal_interop MWXR_LIBVULKAN="${R}kosmickrisp-arm64/lib/libvulkan.1.dylib"

export VR_OVERRIDE="Z:\\private\\tmp\\${work:t}"
export VR_CONFIG_PATH='C:\ProgramData\xrizer' VR_LOG_PATH='C:\ProgramData\xrizer' XRIZER_STATE_HOME='C:\ProgramData' RUST_LOG=xrizer=info
for probe in frames vkframes; do
 if ! "$WINELOADER" "./$probe.exe" >"$probe.log" 2>&1 || ! grep '^PASS ' "$probe.log"; then
  tail -30 "$probe.log"
  exit 1
 fi
done
grep -q 'imported MTLTexture (r=0)' vkframes.log
