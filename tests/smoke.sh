#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n install.sh
bash -n start.sh
bash install.sh --help | grep -q 'daily|required|off'
if bash install.sh --reboot invalid 2>/dev/null; then exit 1; fi
if bash install.sh --time 99:00 2>/dev/null; then exit 1; fi
if bash install.sh --not-an-option 2>/dev/null; then exit 1; fi
if command -v systemd-analyze >/dev/null; then
  systemd-analyze calendar '*-*-* 04:30:00 Europe/Moscow' >/dev/null
fi
echo 'Smoke tests passed (no host changes).'
