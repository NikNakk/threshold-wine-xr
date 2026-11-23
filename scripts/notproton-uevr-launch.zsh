#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Starts a NotProton game with UEVR (docs/uevr.md), as a Steam launch option:
#
#   MWXR_UEVR=1 /path/to/notproton-uevr-launch.zsh %command%
#
# NotProton runs launch options through /bin/sh, so this receives the compat tool's command.
# It runs that command unchanged and, for the game's own launch, waits in the background for
# the game's wineserver and then runs notproton-uevr.zsh, whose injector waits for the
# game's window. NotProton cannot start a companion process itself yet.
# The other MWXR_UEVR_* settings pass through; MWXR_UEVR_START_TIMEOUT (default 180 s)
# bounds the wait for the game to start.
set -u
repo=${0:A:h:h}
compat=${STEAM_COMPAT_DATA_PATH:-}

# MWXR_UEVR=1 (or an explicit MWXR_UEVR_DIR) turns it on, as in the in-process wrapper.
if [[ ( ${MWXR_UEVR:-0} == 1 || -n ${MWXR_UEVR_DIR:-} ) && -n ${compat} && ${argv[(Ie)waitforexitandrun]} -gt 0 ]]; then
  helper=${MWXR_UEVR_HELPER:-${repo}/scripts/notproton-uevr.zsh}
  timeout=${MWXR_UEVR_START_TIMEOUT:-180}
  log=${compat}/uevr-launch.log
  {
    print "UEVR launch: waiting for the game in ${compat}"
    # The prefix's wineserver socket, as notproton-uevr.zsh finds it; the game's own launch
    # creates the server, so wait for it rather than start one.
    socket=${MWXR_UEVR_SOCKET:-}
    for (( waited = 0; waited < timeout; ++waited )); do
      if [[ -z ${socket} && -d ${compat}/pfx ]]; then
        socket=/tmp/.wine-$(id -u)/$(printf 'server-%x-%x' $(stat -L -f '%d %i' "${compat}/pfx"))/socket
      fi
      [[ -n ${socket} && -S ${socket} ]] && break
      sleep 1
    done
    if [[ -n ${socket} && -S ${socket} ]]; then
      sleep 2
      zsh "${helper}" "${compat}" > /dev/null 2>&1 && print "UEVR launch: injector finished" ||
        print "UEVR launch: injector failed ($?), see ${compat}/uevr.log"
    else
      print "UEVR launch: the game did not start within ${timeout} s"
    fi
  } >> "${log}" 2>&1 &!
fi
exec "$@"
