#!/bin/zsh
# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
# Compatibility entry point for Threshold XR's Monado service presets.
set -euo pipefail

usage() {
  print -u2 'Usage: monado-sim.zsh on [--rotate] [--pitch DEG] [--yaw DEG] [--size WxH] | off | status'
  exit 2
}

(( $# >= 1 )) || usage
case $1 in
  on) action=simulator ;;
  off) action=restore-headset; (( $# == 1 )) || usage ;;
  status) action=status; (( $# == 1 )) || usage ;;
  *) usage ;;
esac
shift

if [[ -n ${TXR_SERVICE_PRESET_TOOL:-} ]]; then
  exec "$TXR_SERVICE_PRESET_TOOL" "$action" "$@"
fi
if command -v threshold-xr-service >/dev/null; then
  exec threshold-xr-service "$action" "$@"
fi
for app in "$HOME/Applications/Threshold XR.app" "/Applications/Threshold XR.app"; do
  helper="$app/Contents/Helpers/threshold-xr-service"
  if [[ -x "$helper" ]]; then
    exec "$helper" "$action" "$@"
  fi
done
source_root=${TXR_APP_SOURCE:-$HOME/Threshold XR}
if [[ -f "$source_root/Package.swift" ]]; then
  exec swift run --package-path "$source_root" threshold-xr-service "$action" "$@"
fi
print -u2 'Install Threshold XR or set TXR_SERVICE_PRESET_TOOL to its threshold-xr-service executable.'
exit 1
