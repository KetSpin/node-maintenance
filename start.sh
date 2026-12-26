#!/usr/bin/env bash
# Interactive bootstrap. Always keep the installer on disk so it can install
# itself, and leave the terminal's stdin available for menu input.
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || { echo 'Run as root (sudo -i).' >&2; exit 1; }
command -v curl >/dev/null || { echo 'Install curl first.' >&2; exit 1; }

url=https://raw.githubusercontent.com/KetSpin/node-maintenance/main/install.sh
tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
curl -fsSL --retry 3 --connect-timeout 15 -H 'Cache-Control: no-cache' "$url?v=$(date +%s)" -o "$tmp"
bash -n "$tmp"
[[ -s "$tmp" ]] || { echo 'Empty installer download.' >&2; exit 1; }
# Keep the menu available even before automation is installed.
if [[ ! -f /usr/local/sbin/node-maintenance ]]; then
  bash "$tmp" --launcher-only
fi
bash "$tmp" --menu "$@"
