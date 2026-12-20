#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
set -euo pipefail
repo=${0:A:h:h}
: ${DXMT_SOURCE_DIR:?DXMT headers with IDXMTNativeDevice2}
: ${MWXR_WINE_SDK:?Wine SDK containing bin/winebuild}
: ${MWXR_WINE_SOURCE:?Wine source headers matching the pinned Proton reference}
: ${MWXR_WINE_RUNTIME:?Wine 11 runtime directory containing lib/wine/x86_64-unix/ntdll.so}
: ${MWXR_NATIVE_LOADER:?x86_64 Khronos libopenxr_loader.dylib}
: ${OPENXR_SOURCE_DIR:?Khronos SDK source containing specification/registry/xr.xml}
vulkan_headers=${VULKAN_HEADERS_DIR:-/opt/homebrew/include}
root=${MWXR_IN_PROCESS_BUILD:-${repo}/build-in-process/gate}
mkdir -p "${root}/generated" "${root}/support/wine" "${root}/x86_64-windows" "${root}/x86_64-unix"
python3 "${repo}/tools/generate_in_process.py" \
 --xml "${OPENXR_SOURCE_DIR}/specification/registry/xr.xml" --output "${root}/generated"
for header in debug.h list.h unixlib.h; do
 ln -sf "${MWXR_WINE_SOURCE}/include/wine/${header}" "${root}/support/wine/${header}"
done
cp "${repo}/src/in_process/proton/loader_structs.h" "${root}/generated/"
print '#define HAVE_UNISTD_H 1' > "${root}/generated/config.h"
inc=(-ffile-prefix-map="${repo}=." -I"${vulkan_headers}" -I"${repo}/src/in_process" -I"${repo}/src/in_process/proton" \
 -I"${root}/generated" -I"${root}/support" -I"${MWXR_WINE_SDK}/include/wine/windows")
pe_lib=${MWXR_WINE_SDK}/lib/wine/x86_64-windows
# PE graphics: OpenXR adaptation plus the renderer-neutral interop backends.
graphics_objects=()
# grep exits 1 when the header lacks the interface and 2 when it cannot be
# read; only the first may build without foveation, and a release never may.
foveation_flags=()
dxmt_header=${DXMT_SOURCE_DIR}/include/dxmt_native_interop.h
if grep -q 'struct IDXMTNativeContext2 ' "${dxmt_header}"; then
 foveation_flags=(-DMWXR_DXMT_TARGET_FOVEATION=1)
elif (( $? != 1 )); then
 print -u2 "error: cannot read ${dxmt_header}"; exit 1
elif [[ ${MWXR_REQUIRE_DXMT_FOVEATION:-0} == 1 ]]; then
 print -u2 "error: ${dxmt_header} has no IDXMTNativeContext2; DXMT foveation is required"; exit 1
else
 print -u2 "warning: ${dxmt_header} has no IDXMTNativeContext2; building without DXMT foveation"
fi
for source in graphics graphics_vulkan graphics_interop graphics_interop_dxmt; do
 x86_64-w64-mingw32-g++ -c -ffile-prefix-map="${repo}=." -fno-exceptions -fno-rtti -fcheck-new -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES "${foveation_flags[@]}" \
  -I"${vulkan_headers}" -I"${repo}/src/in_process" -I"${root}/generated" -I"${root}/support" -I"${DXMT_SOURCE_DIR}/include" -I"${DXMT_SOURCE_DIR}/include/native/directx" \
  "${repo}/src/in_process/${source}.cpp" -o "${root}/${source}.o"
 graphics_objects+=("${root}/${source}.o")
done
x86_64-w64-mingw32-gcc -shared -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES "${inc[@]}" \
 "${repo}/src/in_process/openxr_loader.c" "${root}/generated/loader_thunks.c" "${graphics_objects[@]}" \
 "${pe_lib}/libwinecrt0.a" "${pe_lib}/libntdll.a" -lkernel32 -ldxgi -ldxguid \
 -Wl,--export-all-symbols -o "${root}/x86_64-windows/wineopenxr.dll"
"${MWXR_WINE_SDK}/bin/winebuild" --builtin "${root}/x86_64-windows/wineopenxr.dll"
clang -arch x86_64 -shared -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES -DWINE_UNIX_LIB "${inc[@]}" \
 "${repo}/src/in_process/openxr.c" "${root}/generated/openxr_thunks.c" "${repo}/src/in_process/graphics_native.m" \
 "${repo}/src/in_process/graphics_interop_native.m" \
 -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO \
 "${MWXR_NATIVE_LOADER}" "${MWXR_WINE_RUNTIME}/lib/wine/x86_64-unix/ntdll.so" \
 -Wl,-install_name,@rpath/wineopenxr.so -Wl,-rpath,"${MWXR_NATIVE_LOADER:h}" \
 -Wl,-rpath,"${MWXR_WINE_RUNTIME}/lib/wine/x86_64-unix" \
 -o "${root}/x86_64-unix/wineopenxr.so"
# The Vulkan Metal interop layer for runners with an unmodified Wine, beside the native
# module of each architecture (docs/vulkan-runner-independent.md).
build_layer() {
 clang -arch $1 -dynamiclib -fobjc-arc -O2 -ffile-prefix-map="${repo}=." -I"${vulkan_headers}" \
  "${repo}/src/vulkan_layer/txr_metal_interop.m" -framework Metal -framework IOSurface -framework Foundation \
  -install_name @rpath/libVkLayer_txr_metal_interop.dylib -o "${root}/$2/libVkLayer_txr_metal_interop.dylib"
 cp "${repo}/src/vulkan_layer/VkLayer_txr_metal_interop.json" "${root}/$2/"
}
build_layer x86_64 x86_64-unix
# FEX runners (CrossOver Preview) run Wine as arm64 and FEX emulates the x86_64 PE half, so
# only the native module needs a second build, against that runner's arm64 ntdll.so.
if [[ -n ${MWXR_WINE_RUNTIME_ARM64:-} ]]; then
 : ${MWXR_NATIVE_LOADER_ARM64:?arm64 Khronos libopenxr_loader.dylib for the FEX build}
 mkdir -p "${root}/aarch64-unix"
 clang -arch arm64 -shared -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES -DWINE_UNIX_LIB "${inc[@]}" \
  "${repo}/src/in_process/openxr.c" "${root}/generated/openxr_thunks.c" "${repo}/src/in_process/graphics_native.m" \
  "${repo}/src/in_process/graphics_interop_native.m" \
  -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO \
  "${MWXR_NATIVE_LOADER_ARM64}" "${MWXR_WINE_RUNTIME_ARM64}/lib/wine/aarch64-unix/ntdll.so" \
  -Wl,-install_name,@rpath/wineopenxr.so -Wl,-rpath,"${MWXR_NATIVE_LOADER_ARM64:h}" \
  -Wl,-rpath,"${MWXR_WINE_RUNTIME_ARM64}/lib/wine/aarch64-unix" \
  -o "${root}/aarch64-unix/wineopenxr.so"
 build_layer arm64 aarch64-unix
fi
print "Built experimental D3D11/Vulkan-to-Metal runtime at ${root}."

x86_64-w64-mingw32-gcc -I"${OPENXR_SOURCE_DIR}/include" \
 "${repo}/tests/windows/in_process_gate.c" -o "${root}/in_process_gate.exe"
x86_64-w64-mingw32-gcc -std=c11 -municode -static \
 "${repo}/src/windows/offscreen_unity_window.c" -luser32 -o "${root}/offscreen_unity_window.exe"

x86_64-w64-mingw32-g++ -static -I"${vulkan_headers}" -I"${OPENXR_SOURCE_DIR}/include" \
 "${repo}/tests/windows/openxr_vulkan_probe.cpp" -o "${root}/openxr_vulkan_probe.exe"

x86_64-w64-mingw32-g++ -static -I"${vulkan_headers}" \
 -I"${repo}/third_party/openvr" \
 "${repo}/tests/windows/openvr_vulkan_probe.cpp" -o "${root}/openvr_vulkan_probe.exe"

# Diagnostic-only Metal readback helper for runtime-owned image verification.
x86_64-w64-mingw32-gcc -shared -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES "${inc[@]}" \
 "${repo}/tests/in_process/metal_probe_pe.c" "${pe_lib}/libwinecrt0.a" "${pe_lib}/libntdll.a" \
 -Wl,--export-all-symbols -o "${root}/x86_64-windows/wine_metal_probe.dll"
"${MWXR_WINE_SDK}/bin/winebuild" --builtin "${root}/x86_64-windows/wine_metal_probe.dll"
clang -arch x86_64 -shared -I"${repo}/tests/in_process" \
 "${repo}/tests/in_process/metal_probe_native.m" -framework Metal -framework Foundation \
 -o "${root}/x86_64-unix/wine_metal_probe.so"
x86_64-w64-mingw32-g++ -static -I"${OPENXR_SOURCE_DIR}/include" \
 "${repo}/tests/windows/in_process_swapchain.cpp" -ld3d11 -ldxguid -o "${root}/in_process_swapchain.exe"

# Host architecture, using the same generated ABI and native swapchain adapter as the bridge.
clang -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES -DWINE_UNIX_LIB "${inc[@]}" \
 "${repo}/tests/in_process/depth_layer_test.c" "${repo}/src/in_process/graphics_native.m" \
 -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO \
 -Wl,-dead_strip -o "${root}/depth_layer_test"
"${root}/depth_layer_test"

# Compile the isolated Metal regression test, runnable on a GPU host with
# MTL_DEBUG_LAYER=1 "$root/auto_depth_test". No headset or Wine prefix required.
clang -fobjc-arc -I"$vulkan_headers" -c "$repo/tests/in_process/auto_depth_layer.m" -o "$root/auto_depth_layer.o"
clang -D__WINESRC__ -D_WIN64 -DWINE_NO_LONG_TYPES -DWINE_UNIX_LIB "${inc[@]}" \
 "$repo/tests/in_process/auto_depth_test.m" "$root/auto_depth_layer.o" \
 -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO -framework IOSurface \
 -Wl,-dead_strip -o "$root/auto_depth_test"
