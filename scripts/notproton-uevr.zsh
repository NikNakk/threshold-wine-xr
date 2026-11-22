#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Inject UEVR into a game NotProton is running (docs/uevr.md). NotProton cannot start a
# companion process yet, so this joins the game's own prefix and wineserver from outside.
#
#   notproton-uevr.zsh APPID|COMPATDATA_DIR [mwxr-uevr-inject.exe options...]
#
# Press Play first: this refuses to start a wineserver of its own in the game's prefix.
# MWXR_UEVR_DIR names the UEVR release folder; the other MWXR_UEVR_* settings pass through.
set -euo pipefail
repo=${0:A:h:h}
[[ $# -ge 1 ]] || { print -u2 'usage: notproton-uevr.zsh APPID|COMPATDATA_DIR [injector options...]'; exit 2; }
target=$1; shift
support=${MWXR_NOTPROTON_SUPPORT:-$HOME/Library/Application Support/notproton}
build=${MWXR_NOTPROTON_BUILD:-26.3.0.39832}
injector=${MWXR_UEVR_INJECTOR:-${repo}/build-in-process/uevr/mwxr-uevr-inject.exe}
steam=$HOME/Library/Application\ Support/Steam

if [[ -d ${target} ]]; then
  compat=${target:A}
elif [[ ${target} == <-> ]]; then
  # Every Steam library, from macOS Steam's own list.
  libraries=("${steam}")
  vdf=${steam}/steamapps/libraryfolders.vdf
  [[ -f ${vdf} ]] && libraries+=(${(f)"$(sed -nE 's/^[[:space:]]*"path"[[:space:]]+"(.*)"[[:space:]]*$/\1/p' "${vdf}")"})
  compat=""
  for library in "${libraries[@]}"; do
    [[ -d ${library}/steamapps/compatdata/${target}/pfx ]] && { compat=${library}/steamapps/compatdata/${target}; break; }
  done
  [[ -n ${compat} ]] || { print -u2 "No NotProton prefix for app ${target} in any Steam library"; exit 1; }
else
  print -u2 "${target}: neither an app ID nor a compatdata folder"; exit 2
fi
export WINEPREFIX=${compat}/pfx
[[ -f ${WINEPREFIX}/system.reg ]] || { print -u2 "${WINEPREFIX} is not a Wine prefix"; exit 1; }

# Wine's per-prefix server socket; a client started without one would start its own server.
socket=/tmp/.wine-$(id -u)/$(printf 'server-%x-%x' $(stat -L -f '%d %i' "${WINEPREFIX}"))/socket
[[ -S ${socket} ]] || { print -u2 "The game is not running in ${WINEPREFIX}; press Play first"; exit 1; }

# The base runner of the game's build speaks its wineserver's protocol; variants only add files.
cx=${support}/runners/crossover-${build}/CrossOver
unix=${cx}/lib/wine/x86_64-unix
[[ -x ${unix}/wine && -x ${cx}/bin/wineserver ]] || { print -u2 "No NotProton runner for CrossOver ${build} in ${support}"; exit 1; }
[[ -f ${injector} ]] || { print -u2 "Build the injector first: scripts/build-uevr-injector.zsh"; exit 1; }
: ${MWXR_UEVR_DIR:?the UEVR release folder holding UEVRBackend.dll}
[[ -f ${MWXR_UEVR_DIR}/UEVRBackend.dll ]] || { print -u2 "No UEVRBackend.dll in ${MWXR_UEVR_DIR}"; exit 1; }

# Client and server must agree on msync; NotProton records what the game's launch used.
msync=0
[[ -r ${compat}/notproton-msync ]] && msync=$(tr -d ' \t\n' < "${compat}/notproton-msync")
log=${MWXR_UEVR_LOG:-${compat}/uevr.log}
print "UEVR: injecting from ${MWXR_UEVR_DIR} into ${WINEPREFIX}; log ${log}"
export WINEMSYNC=${msync} WINEDEBUG=${WINEDEBUG:--all} CX_ROOT=${cx}
export WINELOADER=${unix}/wine WINESERVER=${cx}/bin/wineserver
export WINEDLLPATH=${cx}/lib/wine/x86_64-windows:${unix}
export MWXR_UEVR_DIR
"${unix}/wine" "${injector}" "$@" > "${log}" 2>&1 && rc=0 || rc=$?
cat "${log}"
exit ${rc}
