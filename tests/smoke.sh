#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n install.sh
bash -n start.sh
# All systemd timer listings must be non-interactive.
if grep 'systemctl.*list-timers' install.sh | grep -v -- '--no-pager' >/dev/null; then
  echo 'A timer listing can open a pager' >&2; exit 1
fi
# The update manifest must match the exact installer bytes.
if command -v sha256sum >/dev/null; then
  actual=$(sha256sum install.sh | awk '{print $1}')
else
  actual=$(shasum -a 256 install.sh | awk '{print $1}')
fi
[[ $actual == "$(cat install.sha256)" ]]
bash install.sh --help | grep -q 'daily|required|off'
bash install.sh --help | grep -q -- '--run-now'
bash install.sh --help | grep -q -- '--purge'
bash install.sh --help | grep -q -- '--launcher-only'
if bash install.sh --reboot invalid 2>/dev/null; then exit 1; fi
if bash install.sh --time 99:00 2>/dev/null; then exit 1; fi
if bash install.sh --not-an-option 2>/dev/null; then exit 1; fi
if command -v systemd-analyze >/dev/null; then
  systemd-analyze calendar '*-*-* 04:30:00 Europe/Moscow' >/dev/null
fi
# Test the production OS guard without changing /etc/os-release.
os_guard=$(sed -n '/^case "\${ID:-}:\${VERSION_ID:-}" in$/,/^esac$/p' install.sh)
[[ -n "$os_guard" ]]
for version in 24.04 26.04; do
  ID=ubuntu VERSION_ID="$version" bash -c 'die() { exit 1; }; '"$os_guard"
done
for pair in ubuntu:25.10 debian:26.04; do
  if ID="${pair%:*}" VERSION_ID="${pair#*:}" bash -c 'die() { exit 1; }; '"$os_guard"; then
    echo "Unexpectedly accepted unsupported OS: $pair" >&2
    exit 1
  fi
done
echo 'Smoke tests passed (no host changes).'
