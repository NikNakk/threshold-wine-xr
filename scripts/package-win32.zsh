#!/bin/zsh
# SPDX-License-Identifier: LGPL-2.1-or-later
set -euo pipefail
cd "${0:A:h:h}"
: ${DXMT_SOURCE_DIR:?DXMT checkout}
: ${DXMT_WIN32_STAGE:?DXMT installation with i386-windows}
B=${1:-dist/threshold-xr-win32}
[[ ! -e "$B" && ! -e "$B.zip" ]] || { print -u2 "Choose a fresh output directory"; exit 1; }
root=${MWXR_WOW64_BUILD:-build-in-process/win32}
mkdir -p "$B"/{verification,xrizer,aarch64-unix,x86_64-unix,licenses}
cp -R dist/xrizer-win32/. "$B/xrizer/"
mkdir "$B/i386-windows"
cp "$root/i386-windows/wineopenxr.dll" "$DXMT_WIN32_STAGE"/i386-windows/{d3d11,d3d10core,dxgi,winemetal}.dll "$B/i386-windows/"
cp "$root"/aarch64-unix/wineopenxr.so "$B/aarch64-unix/"
cp "$root"/x86_64-unix/{wineopenxr.so,libopenxr_loader.dylib} "$B/x86_64-unix/"
i686-w64-mingw32-g++ -std=c++17 -static -Ithird_party/openvr tests/windows/openvr_win32.cpp -ld3d11 -o "$B/verification/frames.exe"
i686-w64-mingw32-g++ -static -I"${VULKAN_HEADERS_DIR:-/opt/homebrew/include}" -Ithird_party/openvr tests/windows/openvr_vulkan_probe.cpp -o "$B/verification/vkframes.exe"
cp tests/windows/{openvr_win32,openvr_vulkan_probe}.cpp "$B/verification/"
cp -R LICENSE LICENSES "$B/licenses/"
cp "$DXMT_SOURCE_DIR"/LICENSE "$B/licenses/DXMT"
cp "$DXMT_SOURCE_DIR"/LICENSE.OLD "$B/licenses/DXMT.OLD"
cp third_party/openvr/LICENSE "$B/licenses/OpenVR"
cp scripts/test-win32.zsh "$B/"
echo '{"file_format_version":"1.0.0","runtime":{"name":"Threshold Win32","library_path":"wineopenxr.dll"}}' > "$B/wineopenxr32.json"
cp docs/wow64.md "$B/README.md"
(cd "$B" && find . -type f ! -path ./SHA256SUMS -print0 | xargs -0 shasum -a 256 > SHA256SUMS)
(cd "${B:h}" && zip -qr "${B:t}.zip" "${B:t}")
