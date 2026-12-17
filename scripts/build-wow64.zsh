#!/bin/zsh
# SPDX-License-Identifier: LGPL-2.1-or-later
set -euo pipefail
repo=${0:A:h:h}
root=${MWXR_WOW64_BUILD:-$repo/build-in-process/win32}
src=$repo/src/in_process
gen=$root/generated
mkdir -p "$gen" "$root/support/wine" "$root/i386-windows" "$root/x86_64-unix"
python3 "$repo/tools/generate_in_process.py" --xml "$OPENXR_SOURCE_DIR/specification/registry/xr.xml" --output "$gen"
python3 "$repo/tools/generate_wow64.py" "$gen"
cp "$src/proton/loader_structs.h" "$gen/"
print '#define HAVE_UNISTD_H 1' > "$gen/config.h"
for header in debug.h list.h unixlib.h; do
 ln -sf "$MWXR_WINE_SOURCE/include/wine/$header" "$root/support/wine/$header"
done
flags=(-D__WINESRC__ -DWINE_NO_LONG_TYPES -I"${VULKAN_HEADERS_DIR:-/opt/homebrew/include}" -I"$src" -I"$src/proton" -I"$gen" -I"$root/support")
build_native() {
 local arch=$1 unix=$2 runtime=$3 loader=$4
 mkdir -p "$root/$unix"
 cp "$loader" "$root/$unix/libopenxr_loader.dylib"
 clang -arch "$arch" -shared -D_WIN64 -DWINE_UNIX_LIB "${flags[@]}" -I"$MWXR_WINE_SDK/include/wine/windows" \
 "$src/openxr.c" "$gen/openxr_thunks.c" "$src/wow64.c" "$src/graphics_native.m" "$src/graphics_interop_native.m" \
 -framework Metal -framework Foundation -framework CoreGraphics -framework ImageIO \
 "$loader" "$runtime/lib/wine/$unix/ntdll.so" \
 -Wl,-headerpad_max_install_names -Wl,-install_name,@rpath/wineopenxr.so -Wl,-rpath,@loader_path -o "$root/$unix/wineopenxr.so"
 codesign --force --sign - "$root/$unix/wineopenxr.so"
}
build_native x86_64 x86_64-unix "$MWXR_WINE_RUNTIME" "$MWXR_NATIVE_LOADER"
if [[ -n ${MWXR_WINE_RUNTIME_ARM64:-} ]]; then
 build_native arm64 aarch64-unix "$MWXR_WINE_RUNTIME_ARM64" "$MWXR_NATIVE_LOADER_ARM64"
fi
pe=$MWXR_WINE_SDK/lib/wine/i386-windows
i686-w64-mingw32-g++ -c -std=c++17 -fno-exceptions -fno-rtti "${flags[@]}" "$src/graphics_vulkan.cpp" -o "$root/vulkan.o"
i686-w64-mingw32-g++ -c -std=c++17 -fno-exceptions -fno-rtti "${flags[@]}" -I"$DXMT_SOURCE_DIR/include" \
 "$src/wow64_graphics.cpp" -o "$root/wow64_graphics.o"
i686-w64-mingw32-gcc -shared -I"$MWXR_WINE_SDK/include/wine/windows" "${flags[@]}" "$src/openxr_loader.c" "$gen/wow64_loader.c" \
 "$root/wow64_graphics.o" "$root/vulkan.o" "$pe/libwinecrt0.a" "$pe/libntdll.a" -ldxgi -ldxguid \
 -Wl,--kill-at -Wl,--export-all-symbols -o "$root/i386-windows/wineopenxr.dll"
"$MWXR_WINE_SDK/bin/winebuild" --builtin "$root/i386-windows/wineopenxr.dll"
