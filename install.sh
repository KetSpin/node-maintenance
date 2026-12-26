#!/usr/bin/env bash
# Node Maintenance for Ubuntu 24.04 LTS.
set -Eeuo pipefail

name=node-maintenance
base=/etc/node-maintenance
state=/var/lib/node-maintenance
config=$base/config
apt_config=/etc/apt/apt.conf.d/99-node-maintenance
journal_config=/etc/systemd/journald.conf.d/99-node-maintenance.conf
unit=/etc/systemd/system/node-maintenance.service
timer=/etc/systemd/system/node-maintenance.timer
bin=/usr/local/sbin/node-maintenance
docker_config=/etc/docker/daemon.json

say() { printf '[%s] %s\n' "$name" "$*"; }
die() { say "ERROR: $*" >&2; exit 1; }

help() {
  cat <<'EOF'
Usage:
  sudo bash install.sh [--reboot daily|required|off] [--time auto|HH:MM] [--no-docker]
  sudo node-maintenance --status
  sudo node-maintenance --uninstall
  bash install.sh --help

Default: daily reboot, host-specific 04:00–06:59 Europe/Moscow slot.
A repeated install preserves the selected reboot mode and time.
EOF
}

mode=daily
schedule=auto
docker_enabled=yes
action=install
if [[ -f "$config" && -r "$config" ]]; then
  # This is our root-owned configuration, not downloaded input.
  . "$config"
  mode=${REBOOT_MODE:-daily}
  schedule=${REBOOT_TIME:-auto}
  docker_enabled=${DOCKER_ENABLED:-yes}
fi
while (($#)); do
  case "$1" in
    --reboot) [[ $# -ge 2 ]] || die 'Missing reboot mode'; mode=$2; shift 2 ;;
    --time) [[ $# -ge 2 ]] || die 'Missing time'; schedule=$2; shift 2 ;;
    --no-docker) docker_enabled=no; shift ;;
    --docker) docker_enabled=yes; shift ;;
    --status) action=status; shift ;;
    --uninstall) action=uninstall; shift ;;
    --scheduled) action=scheduled; shift ;;
    --help|-h) help; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ $mode =~ ^(daily|required|off)$ ]] || die 'Expected --reboot daily|required|off.'
[[ $schedule == auto || $schedule =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die 'Expected --time auto or HH:MM.'
[[ $EUID -eq 0 ]] || die 'Run with sudo or as root.'
[[ -r /etc/os-release ]] || die 'Missing os-release.'
. /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 24.04 ]] || die 'Supported OS: Ubuntu 24.04 LTS.'
[[ -d /run/systemd/system ]] || die 'A running systemd host is required.'

# An instance lock avoids concurrent installs, uninstalls or maintenance runs.
exec 9>/run/lock/node-maintenance.lock
flock -n 9 || die 'Another node-maintenance operation is running.'

if [[ $action == status ]]; then
  [[ ! -f "$config" ]] || cat "$config"
  systemctl list-timers --all node-maintenance.timer apt-daily.timer apt-daily-upgrade.timer logrotate.timer
  systemctl --failed --no-pager
  journalctl --disk-usage
  df -h /
  if command -v docker >/dev/null; then
    docker ps --format 'table {{.Names}}\t{{.Status}}' || true
    docker ps -q | xargs -r docker inspect --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} logs={{.HostConfig.LogConfig.Type}}' || true
  fi
  exit 0
fi

if [[ $action == scheduled ]]; then
  [[ -f "$config" ]] || die 'Not installed.'
  say "Scheduled run: $(date -Is)"
  df -h /
  journalctl --disk-usage
  # Native APT handles updates; never deliberately reboot during an APT transaction.
  [[ $mode != off ]] || { say 'Reboot disabled.'; exit 0; }
  if [[ $mode == required && ! -f /run/reboot-required ]]; then
    say 'No reboot required.'
    exit 0
  fi
  for apt_unit in apt-daily.service apt-daily-upgrade.service; do
    if systemctl is-active --quiet "$apt_unit"; then
      say "$apt_unit is active; skipping reboot."
      exit 0
    fi
  done
  # apt/dpkg use POSIX record locks rather than flock. Check without deleting locks.
  if ! python3 - <<'PY'
import fcntl, os, sys
fds = []
try:
    for path in ("/var/lib/dpkg/lock", "/var/lib/dpkg/lock-frontend",
                 "/var/lib/apt/lists/lock", "/var/cache/apt/archives/lock"):
        try:
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        except FileNotFoundError:
            continue
        fds.append(fd)
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError as exc:
    print("Package manager lock unavailable:", exc, file=sys.stderr)
    sys.exit(1)
finally:
    for fd in fds:
        os.close(fd)
PY
  then
    say 'APT is busy; skipping reboot.'
    exit 0
  fi
  audit=$(dpkg --audit)
  if [[ -n "$audit" ]]; then
    printf '%s\n' "$audit" >&2
    die 'Incomplete dpkg transaction; reboot skipped.'
  fi
  # Protect running Docker workloads from going offline after reboot.
  if command -v docker >/dev/null && systemctl is-active --quiet docker.service; then
    if ! systemctl is-enabled --quiet docker.service; then
      die 'Docker is running but not enabled at boot; reboot skipped.'
    fi
    if ! ids=$(docker ps -q); then
      die 'Cannot inspect Docker; reboot skipped.'
    fi
    if [[ -n "$ids" ]]; then
      # Container IDs are emitted by Docker, one hexadecimal ID per line.
      mapfile -t active_ids <<< "$ids"
      if ! policies=$(docker inspect --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}}' "${active_ids[@]}"); then
        die 'Cannot inspect Docker restart policies; reboot skipped.'
      fi
      while IFS= read -r line; do
        case "$line" in
          *" restart=always"|*" restart=unless-stopped") ;;
          *) die "Container not configured to restart at boot: $line; reboot skipped." ;;
        esac
      done <<< "$policies"
    fi
  fi
  say 'Requesting an orderly reboot.' 
  systemctl --no-block reboot
  exit 0
fi

restore_docker() {
  if [[ -f "$state/docker.applied.sha256" ]]; then
    if [[ -f "$docker_config" && ! -L "$docker_config" ]] &&
       [[ $(sha256sum "$docker_config" | awk '{print $1}') == "$(cat "$state/docker.applied.sha256")" ]]; then
      if [[ -f "$state/docker.original" ]]; then
        cp -a "$state/docker.original" "$docker_config"
      else
        rm -f "$docker_config"
      fi
      rm -f "$state/docker.applied.sha256" "$state/docker.original"
      say 'Docker settings restored; effective after a Docker/host restart.'
    else
      say 'Docker settings changed externally; leaving them and the backup untouched.'
    fi
  fi
}

if [[ $action == uninstall ]]; then
  systemctl disable --now node-maintenance.timer || true
  restore_docker
  rm -f "$timer" "$unit" "$bin" "$config" "$apt_config" "$journal_config"
  systemctl daemon-reload
  systemctl restart systemd-journald
  say 'Removed maintenance timer and drop-ins. Native APT/logrotate timers and packages remain.'
  exit 0
fi

# Installation must be from a saved script, not piped directly.
[[ -f "$0" ]] || die 'Download install.sh to a file before running it.'
if [[ $schedule == auto ]]; then
  [[ -s /etc/machine-id ]] || die 'Missing machine-id; specify --time.'
  slot=$(cksum < /etc/machine-id | awk '{print $1 % 180}')
  printf -v actual_time '%02d:%02d' "$((4 + slot / 60))" "$((slot % 60))"
else
  actual_time=$schedule
fi
calendar="*-*-* ${actual_time}:00 Europe/Moscow"
systemd-analyze calendar "$calendar" >/dev/null

# Ensure a working package manager before changing host configuration.
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
apt-get -o DPkg::Lock::Timeout=300 install -y unattended-upgrades logrotate python3

install -d -m 0700 "$base" "$state"
install -d -m 0755 /etc/systemd/journald.conf.d
if [[ $(readlink -f "$0") != "$bin" ]]; then
  install -m 0755 "$0" "$bin"
fi

cat > "$apt_config" <<'EOF'
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
EOF

cat > "$journal_config" <<'EOF'
[Journal]
Storage=persistent
Compress=yes
SystemMaxUse=100M
SystemMaxFileSize=20M
RuntimeMaxUse=50M
MaxRetentionSec=7day
MaxFileSec=1day
EOF

# Only validated values are written into the root-owned config.
printf 'REBOOT_MODE=%s\nREBOOT_TIME=%s\nDOCKER_ENABLED=%s\n'   "$mode" "$schedule" "$docker_enabled" > "$config"
chmod 0600 "$config"

cat > "$unit" <<'EOF'
[Unit]
Description=Node maintenance and scheduled reboot

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/node-maintenance --scheduled
EOF

cat > "$timer" <<EOF
[Unit]
Description=Daily node maintenance window

[Timer]
OnCalendar=$calendar
Persistent=false
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

# Merge supported Docker log defaults, preserving existing options. No live daemon
# restart, no container recreation, no image updates, no volume deletion.
if [[ $docker_enabled == yes ]] && command -v dockerd >/dev/null; then
  install -d -m 0755 /etc/docker
  if [[ -L "$docker_config" ]]; then
    say 'Docker config is a symlink; leaving it untouched.'
  elif [[ -f "$state/docker.applied.sha256" ]] &&
     { [[ ! -f "$docker_config" ]] ||
       [[ $(sha256sum "$docker_config" | awk '{print $1}') != "$(cat "$state/docker.applied.sha256")" ]]; }; then
    say 'Docker config changed externally; leaving it untouched.'
  else
    tmp=$(mktemp /etc/docker/.node-maintenance.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    if python3 - "$docker_config" "$tmp" <<'PY'
import json, os, sys
src, dst = sys.argv[1:]
if os.path.exists(src):
    with open(src, encoding="utf-8") as f:
        data = json.load(f)
else:
    data = {}
if not isinstance(data, dict):
    sys.exit("Docker daemon.json is not a JSON object")
driver = data.get("log-driver", "local")
if driver not in ("local", "json-file"):
    sys.exit("External Docker logging driver; unchanged.")
data["log-driver"] = driver
options = data.setdefault("log-opts", {})
if not isinstance(options, dict):
    sys.exit("Docker log-opts is not a JSON object")
options.setdefault("max-size", "10m")
options.setdefault("max-file", "3")
with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
    then
      if dockerd --validate --config-file "$tmp" >/dev/null; then
        if [[ ! -f "$state/docker.applied.sha256" && -f "$docker_config" ]]; then
          cp -a "$docker_config" "$state/docker.original"
        fi
        chmod 0600 "$tmp"
        mv "$tmp" "$docker_config"
        sha256sum "$docker_config" | awk '{print $1}' > "$state/docker.applied.sha256"
        say 'Docker log defaults configured; effective for new containers after daemon restart.'
      else
        say 'Docker validation failed; original config unchanged.'
      fi
    else
      say 'Docker config not modified.'
    fi
    rm -f "$tmp"
    trap - EXIT
  fi
elif [[ $docker_enabled == no ]]; then
  restore_docker
fi

# Activate without rebooting immediately.
systemctl daemon-reload
systemctl restart systemd-journald
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer logrotate.timer
systemctl enable node-maintenance.timer
systemctl restart node-maintenance.timer
say "Installed. Reboot mode: $mode; daily window: $actual_time MSK."
systemctl list-timers --all node-maintenance.timer

if command -v docker >/dev/null; then
  while IFS= read -r line; do
    case "$line" in
      *" restart=no"|*" restart=on-failure"|*" restart=")
        say "WARNING: container may not start on host reboot: $line" ;;
    esac
  done < <(docker ps -q | xargs -r docker inspect --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}}' || true)
fi
