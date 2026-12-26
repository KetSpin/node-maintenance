#!/usr/bin/env bash
# Interactive bootstrap. Always keep the installer on disk so it can install
# itself, and leave the terminal's stdin available for menu input.
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || { echo 'Run as root (sudo -i).' >&2; exit 1; }
command -v curl >/dev/null || { echo 'Install curl first.' >&2; exit 1; }

base_url=https://raw.githubusercontent.com/KetSpin/node-maintenance/main
stamp=$(date +%s)
tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
expected=$(curl -fsSL --connect-timeout 10 --max-time 20 -H 'Cache-Control: no-cache' "$base_url/install.sha256?v=$stamp")
[[ $expected =~ ^[0-9a-f]{64}$ ]] || { echo 'Invalid installer checksum.' >&2; exit 1; }
curl -fL --progress-bar --connect-timeout 10 --max-time 180 -H 'Cache-Control: no-cache' "$base_url/install.sh?v=$stamp" -o "$tmp"
actual=$(sha256sum "$tmp" | awk '{print $1}')
[[ $actual == "$expected" ]] || { echo 'Checksum mismatch. Try again later.' >&2; exit 1; }
bash -n "$tmp"
[[ -s "$tmp" ]] || { echo 'Empty installer download.' >&2; exit 1; }
# This explicit bootstrap command already downloaded and verified the current
# installer. Refresh only the launcher, never activate/reconfigure automation.
bash "$tmp" --launcher-only
bash /usr/local/sbin/node-maintenance --menu --skip-update-check "$@"
