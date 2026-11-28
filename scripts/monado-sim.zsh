#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Switch the Monado service between the real headset and its simulated headset, which runs
# in a desktop window with no one wearing anything (docs/talos-foveation.md).
#
#   monado-sim.zsh on [--rotate] [--pitch DEG] [--yaw DEG] [--size WxH]
#   monado-sim.zsh off
#   monado-sim.zsh status
#
# "on" keeps a copy of the service's launch agent the first time, applies the simulator's
# settings to the live agent and reloads the service; running it again changes only the
# view. "off" puts the copy back and reloads. Games keep their own settings either way.
#   --rotate      turn on the spot, one turn every 25 s (else the head holds still)
#   --pitch DEG   tilt; negative looks down (Talos's menu pool: -35)
#   --yaw DEG     direction to face when holding still
#   --size WxH    simulated display size (default 4000x2040, the PS VR2's)
# The service must be one built with the simulator's rotate, pitch and yaw options
# (Monado integration/foveation-image-maps 4bdc82e50 or later).
set -euo pipefail
label=org.freedesktop.monado.service
agent=${MWXR_MONADO_AGENT:-$HOME/Library/LaunchAgents/${label}.plist}
saved=${MWXR_MONADO_AGENT_SAVED:-$HOME/Library/Application Support/Threshold XR/monado-service.real.plist}
sim_keys=(SIMULATED_DESKTOP SIMULATED_DISPLAY_WIDTH SIMULATED_DISPLAY_HEIGHT XRT_SIMULATED_EYE_GAZE
          SIMULATED_ROTATE SIMULATED_ROTATE_RATE SIMULATED_ROTATE_YAW_DEG SIMULATED_ROTATE_PITCH_DEG)

usage() { sed -n '4,15p' ${0} | sed 's/^# \{0,1\}//' >&2; exit 2; }

reload() {
  launchctl bootout gui/$(id -u)/${label} 2>/dev/null || true
  # bootout returns before the job is gone; bootstrap fails (EIO) until it is.
  for i in {1..10}; do
    launchctl bootstrap gui/$(id -u) "${agent}" 2>/dev/null && return 0
    sleep 1
  done
  print -u2 "monado-sim: could not load ${agent}; run: launchctl bootstrap gui/$(id -u) '${agent}'"
  exit 1
}

set_env() { plutil -replace "EnvironmentVariables.$1" -string "$2" "${agent}"; }
remove_env() { plutil -remove "EnvironmentVariables.$1" "${agent}" 2>/dev/null || true; }

refuse_while_running() {
  # Reloading stops the service, which drops any XR application connected to it.
  if pgrep -qx monado-service; then
    print -u2 'monado-sim: restarting the running Monado service; connected XR applications lose it'
  fi
}

[[ $# -ge 1 ]] || usage
command=$1; shift
[[ -f ${agent} ]] || { print -u2 "monado-sim: no launch agent at ${agent}"; exit 1; }

case ${command} in
  on)
    rotate=0 pitch=0 yaw=0 size=4000x2040
    while [[ $# -gt 0 ]]; do
      case $1 in
        --rotate) rotate=1 ;;
        --pitch) pitch=${2:?}; shift ;;
        --yaw) yaw=${2:?}; shift ;;
        --size) size=${2:?}; shift ;;
        *) usage ;;
      esac
      shift
    done
    [[ ${size} == <->x<-> ]] || usage
    refuse_while_running
    if [[ ! -f ${saved} ]]; then
      if plutil -extract EnvironmentVariables.SIMULATED_DESKTOP raw "${agent}" >/dev/null 2>&1; then
        print -u2 "monado-sim: the live agent already has simulator settings and no saved copy exists at ${saved}; restore it by hand first"
        exit 1
      fi
      mkdir -p "${saved:h}"
      cp "${agent}" "${saved}"
      print "Saved the real headset's agent to ${saved}"
    fi
    # Start from the real agent every time, so options left out return to their defaults.
    cp "${saved}" "${agent}"
    set_env SIMULATED_DESKTOP 1
    set_env SIMULATED_DISPLAY_WIDTH ${size%x*}
    set_env SIMULATED_DISPLAY_HEIGHT ${size#*x}
    set_env XRT_SIMULATED_EYE_GAZE 1
    # Not a headset display: no forced refresh rate, and no exit when it is "lost".
    remove_env XRT_MACOS_REFRESH_RATE_HZ
    set_env XRT_MACOS_EXIT_ON_DISPLAY_LOSS 0
    # The rotate movement also serves a still, aimed head (rate 0).
    set_env SIMULATED_ROTATE 1
    set_env SIMULATED_ROTATE_RATE ${rotate}
    set_env SIMULATED_ROTATE_YAW_DEG ${yaw}
    set_env SIMULATED_ROTATE_PITCH_DEG ${pitch}
    plutil -lint -s "${agent}"
    reload
    print "Monado simulator on: ${size}, $( ((rotate)) && print turning || print "still at yaw ${yaw}"), pitch ${pitch}"
    ;;
  off)
    if [[ ! -f ${saved} ]]; then
      if plutil -extract EnvironmentVariables.SIMULATED_DESKTOP raw "${agent}" >/dev/null 2>&1; then
        print -u2 "monado-sim: simulator settings are live but no saved copy exists at ${saved}; remove them by hand"
        exit 1
      fi
      print 'Monado simulator already off'
      exit 0
    fi
    refuse_while_running
    cp "${saved}" "${agent}"
    rm "${saved}"
    reload
    print 'Monado simulator off: the real headset agent is back'
    ;;
  status)
    if plutil -extract EnvironmentVariables.SIMULATED_DESKTOP raw "${agent}" >/dev/null 2>&1; then
      print -n 'Monado simulator on:'
      for k in ${sim_keys}; do
        v=$(plutil -extract "EnvironmentVariables.${k}" raw "${agent}" 2>/dev/null) && print -n " ${k}=${v}"
      done
      print
    else
      print 'Monado simulator off (real headset)'
    fi
    [[ -f ${saved} ]] && print "Saved real agent: ${saved}"
    launchctl print gui/$(id -u)/${label} >/dev/null 2>&1 && print 'Service agent loaded' ||
      print 'Service agent not loaded'
    ;;
  *) usage ;;
esac
