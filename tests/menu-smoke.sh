#!/usr/bin/env bash
# Exercise the real interactive menu with a fake backend; never mutate the host.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v script >/dev/null || { echo 'SKIP: util-linux script unavailable'; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fixture=$tmp/menu-fixture.sh
cat > "$fixture" <<'STUB'
#!/usr/bin/env bash
set -Eeuo pipefail
if (($#)); then
  printf 'MOCK CALL:'
  printf ' %s' "$@"
  printf '\n'
  exit 0
fi
config=/nonexistent/menu-test-config
say() { printf '%s\n' "$*"; }
die() { say "$*"; exit 1; }
STUB
awk '/^menu\(\) \{/{capture=1} /^if \[\[ \$action == menu \]\]; then/{capture=0} capture{print}' install.sh >> "$fixture"
printf '\nmenu\n' >> "$fixture"
# Confirm guided configuration passes exact validated values to the backend.
out=$(printf '2\n2\n05:30\nn\ny\n0\n' | timeout 10 script -qe -c "bash '$fixture'" /dev/null)
grep -q 'MOCK CALL: --reboot required --time 05:30 --no-docker' <<< "$out"
# A declined confirmation and a bad schedule must not call the backend.
out=$(printf '1\nn\n2\n1\n99:00\n0\n' | timeout 10 script -qe -c "bash '$fixture'" /dev/null)
if grep -q 'MOCK CALL:' <<< "$out"; then exit 1; fi
echo 'Menu smoke tests passed (mock backend, no host changes).'
