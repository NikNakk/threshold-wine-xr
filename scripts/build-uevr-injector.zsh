#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Builds mwxr-uevr-inject.exe (src/windows/uevr_inject.c) and the exit guard it loads
# into the game before UEVR (src/windows/uevr_exit_guard.c). See docs/uevr.md.
set -euo pipefail
repo=${0:A:h:h}
out=${MWXR_UEVR_INJECTOR:-${repo}/build-in-process/uevr/mwxr-uevr-inject.exe}
mkdir -p "${out:h}"
x86_64-w64-mingw32-gcc -std=c11 -O2 -Wall -municode -static \
 "${repo}/src/windows/uevr_inject.c" -lshell32 -o "${out}"
x86_64-w64-mingw32-gcc -std=c11 -O2 -Wall -shared -static \
 "${repo}/src/windows/uevr_exit_guard.c" -o "${out:h}/mwxr-uevr-exit-guard.dll"
print "Built ${out} and ${out:h}/mwxr-uevr-exit-guard.dll"
