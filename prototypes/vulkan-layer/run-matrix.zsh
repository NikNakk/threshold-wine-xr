#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Builds the prototype layer and fixtures, then runs the sharing fixture on a clone of a
# NotProton runner with the Khronos loader installed as the runner's libMoltenVK.dylib.
# The clone is made under WORK; the runner given is never modified.
#
#   run-matrix.zsh RUNNER_DIR HOST LOADER DRIVER_JSON [MODE...]
#     RUNNER_DIR  a NotProton runner (the folder holding CrossOver/)
#     HOST        x86_64 (26.3, or Preview's Rosetta half) or aarch64 (Preview's FEX half)
#     LOADER      a Khronos libvulkan.1.dylib for HOST
#     DRIVER_JSON the Vulkan driver manifest (KosmicKrisp, or one naming the runner's MoltenVK)
#     MODE        plain, image, event, marked or named (default: plain marked)
set -euo pipefail
here=${0:A:h}
layer=${here:h:h}/src/vulkan_layer
runner=${1:A} host=$2 loader=${3:A} driver=${4:A}; shift 4
modes=(${@:-plain marked})
work=${WORK:-${TMPDIR:-/tmp}/txr-vulkan-layer}
mkdir -p "$work"
headers=$(brew --prefix vulkan-headers)/include
clang -arch x86_64 -arch arm64 -dynamiclib -fobjc-arc -O2 -Wall -I"$headers" -I"$layer" "$layer/txr_metal_interop.m" \
  -framework Metal -framework IOSurface -framework Foundation \
  -install_name @rpath/libVkLayer_txr_metal_interop.dylib -o "$work/libVkLayer_txr_metal_interop.dylib"
codesign -f -s - "$work/libVkLayer_txr_metal_interop.dylib" 2>/dev/null
cp "$layer/VkLayer_txr_metal_interop.json" "$work/"
for fixture in vkprobe vkshare; do
  x86_64-w64-mingw32-gcc -O2 -I"$headers" "$here/$fixture.c" -o "$work/$fixture.exe"
done
clone="$work/runner-${runner:t}"
[[ -d $clone ]] || cp -c -R "$runner" "$clone"
cx="$clone/CrossOver"
cp "$loader" "$cx/lib/wine/$host-unix/libMoltenVK.dylib"
chmod u+w "$cx/lib/wine/$host-unix/libMoltenVK.dylib"
if [[ -x $cx/bin/wineloader ]]; then
  wine=$cx/bin/wineloader server=$cx/bin/wineserver
else
  wine=$cx/lib/wine/$host-unix/wine
  [[ -f $wine ]] || wine=$cx/lib/wine/$host-unix/wine.app/Contents/MacOS/wine
  server=$cx/bin/wineserver-x86; [[ $host == aarch64 ]] && server=$cx/bin/wineserver-arm64
  export WINEDLLPATH="$cx/lib/wine/$host-windows:$cx/lib/wine/i386-windows:$cx/lib/wine" WINELOADER=$wine WINESERVER=$server
fi
export WINEPREFIX="$work/prefix-${runner:t}-$host" WINEDEBUG=-all
export VK_DRIVER_FILES=$driver VK_ADD_LAYER_PATH=$work VK_INSTANCE_LAYERS=VK_LAYER_TXR_metal_interop TXR_LAYER_SELFTEST=1
cd "$work"
"$wine" vkprobe.exe 2>/dev/null | head -2
for mode in $modes; do
  "$wine" vkshare.exe 600 $mode 2> "vkshare-$mode.log" | head -2
  grep -E 'txr-layer: (image|semaphore|selftest)' "vkshare-$mode.log" || true
done
"$server" -k 2>/dev/null || true
