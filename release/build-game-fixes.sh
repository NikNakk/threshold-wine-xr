#!/bin/bash
# Copyright 2026 Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Sourced by build.sh once $root, $wine and $RELEASE_WORK are set. Builds the per-game
# Wine DLL fixes listed in release/game-fixes.json from the pinned Wine source plus
# release/patches/wine: x86_64 for Rosetta runners, and ARM64X for FEX runners, whose
# arm64 Wine loads builtin DLLs only from aarch64-windows. An x86_64 DLL there breaks
# Wine's own arm64 callers (msi, urlmon), so the arm64 build is not optional.
# Output: $RELEASE_WORK/game-fixes/<id>/{x86_64-windows,aarch64-windows}/<module>.dll
: "${LLVM_MINGW:?llvm-mingw folder holding bin/arm64ec-w64-mingw32-clang}"
[[ $(uname -m) == arm64 ]] || { echo 'The ARM64X game-fix build needs an arm64 macOS host' >&2; exit 2; }
fixes_source="$RELEASE_WORK/wine-fixes-source"
fixes_out="$RELEASE_WORK/game-fixes"
rm -rf "$fixes_source" "$fixes_out" "$RELEASE_WORK/wine-fixes-x86_64" "$RELEASE_WORK/wine-fixes-arm64x"
mkdir -p "$fixes_source" "$RELEASE_WORK/wine-fixes-x86_64" "$RELEASE_WORK/wine-fixes-arm64x"
git -C "$wine" archive HEAD | tar -x -C "$fixes_source"
# One line per fix: id, then its modules; patches are applied first, in listed order.
fix_lines=$(python3 -I - "$root/release/game-fixes.json" "$root/release/patches/wine" "$fixes_source" <<'PY'
import json, pathlib, re, subprocess, sys
descriptor=json.loads(pathlib.Path(sys.argv[1]).read_text())
assert descriptor['schema']=='threshold-wine-xr/game-fixes-1'
token=re.compile(r'[a-z0-9][a-z0-9_-]{0,63}\Z')
for fix in descriptor['fixes']:
    assert token.fullmatch(fix['id']) and all(token.fullmatch(m) for m in fix['modules'])
    for name in fix['patches']:
        patch=pathlib.Path(sys.argv[2])/name
        assert patch.parent==pathlib.Path(sys.argv[2]) and patch.is_file(), name
        subprocess.run(['patch','-d',sys.argv[3],'-p1','--forward','--quiet','-i',str(patch)],check=True)
    print(fix['id'],*fix['modules'])
PY
)
common=(--disable-tests --without-x --without-freetype --without-gnutls --without-gstreamer --without-sdl
  --without-cups --without-sane --without-usb --without-v4l2 --without-pcap --without-krb5 --without-gphoto
  --without-capi --without-netapi --without-opencl --without-ffmpeg --without-vulkan --without-inotify --without-unwind)
targets_x86_64=(); targets_arm64x=()
while read -r id modules; do
  for module in $modules; do
    targets_x86_64+=("dlls/$module/x86_64-windows/$module.dll")
    targets_arm64x+=("dlls/$module/aarch64-windows/$module.dll")
  done
done <<< "$fix_lines"
# x86_64: the same x86_64 host as the SDK build, so its tools and CRT match.
(cd "$RELEASE_WORK/wine-fixes-x86_64"
 "$fixes_source/configure" CC="clang -arch x86_64" CXX="clang++ -arch x86_64" --build=x86_64-apple-darwin \
  --enable-archs=x86_64 "${common[@]}" > configure.log
 make -j3 "${targets_x86_64[@]}" > make.log)
# ARM64X: arm64ec plus aarch64 in one image, as CrossOver's FEX runners ship their builtins.
(cd "$RELEASE_WORK/wine-fixes-arm64x"
 PATH="$LLVM_MINGW/bin:$PATH" "$fixes_source/configure" --enable-archs=arm64ec,aarch64 "${common[@]}" > configure.log
 PATH="$LLVM_MINGW/bin:$PATH" make -j3 "${targets_arm64x[@]}" > make.log)
while read -r id modules; do
  for module in $modules; do
    mkdir -p "$fixes_out/$id/x86_64-windows" "$fixes_out/$id/aarch64-windows"
    cp "$RELEASE_WORK/wine-fixes-x86_64/dlls/$module/x86_64-windows/$module.dll" "$fixes_out/$id/x86_64-windows/"
    cp "$RELEASE_WORK/wine-fixes-arm64x/dlls/$module/aarch64-windows/$module.dll" "$fixes_out/$id/aarch64-windows/"
  done
done <<< "$fix_lines"
