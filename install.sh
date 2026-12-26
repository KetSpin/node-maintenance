#!/usr/bin/env bash
# Node Maintenance for Ubuntu 24.04 and 26.04 LTS.
set -Eeuo pipefail
# Never let systemd open an interactive pager inside the menu.
export SYSTEMD_PAGER=cat

name=node-maintenance
base=/etc/node-maintenance
state=/var/lib/node-maintenance
config=$base/config
apt_config=/etc/apt/apt.conf.d/99-node-maintenance
journal_config=/etc/systemd/journald.conf.d/99-node-maintenance.conf
unit=/etc/systemd/system/node-maintenance.service
timer=/etc/systemd/system/node-maintenance.timer
bin=/usr/local/sbin/node-maintenance
short_bin=/usr/local/sbin/wnm
docker_config=/etc/docker/daemon.json

say() { printf '[%s] %s\n' "$name" "$*"; }
die() { say "ERROR: $*" >&2; exit 1; }

help() {
  cat <<'EOF'
Usage:
  sudo bash install.sh [--reboot daily|required|off] [--time auto|HH:MM] [--no-docker]
  sudo wnm                         # interactive menu
  sudo node-maintenance --menu
  sudo node-maintenance --status
  sudo node-maintenance --run-now   # maintenance without reboot
  sudo node-maintenance --uninstall # remove automation; retain menu
  sudo node-maintenance --purge     # remove automation and menu
  sudo bash install.sh --launcher-only # install just the menu
  bash install.sh --help

Default: daily reboot, host-specific 04:00–06:59 Europe/Moscow slot.
A repeated install preserves the selected reboot mode and time.
EOF
}

mode=daily
schedule=auto
docker_enabled=yes
action=install
check_updates=yes
if (($# == 0)) && [[ ${0##*/} == node-maintenance || ${0##*/} == wnm ]]; then
  action=menu
fi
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
    --menu) action=menu; shift ;;
    --skip-update-check) check_updates=no; shift ;;
    --status) action=status; shift ;;
    --run-now) action=run_now; shift ;;
    --uninstall) action=uninstall; shift ;;
    --purge) action=purge; shift ;;
    --launcher-only) action=launcher_only; shift ;;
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
case "${ID:-}:${VERSION_ID:-}" in
  ubuntu:24.04|ubuntu:26.04) ;;
  *) die "Supported OS: Ubuntu 24.04 or 26.04 LTS (detected: ${ID:-unknown} ${VERSION_ID:-unknown})." ;;
esac
[[ -d /run/systemd/system ]] || die 'A running systemd host is required.'

# The interactive menu runs before the operation lock: each child invocation
# acquires its own lock, so the menu cannot deadlock the maintenance service.
menu() {
  local script_path=$0 choice answer selected_mode selected_time selected_docker
  local update_hash base_mode base_time base_docker
  local -a args
  if ! { exec 3<>/dev/tty; } 2>/dev/null; then
    die 'Interactive menu requires a terminal. See --help for CLI options.'
  fi


  # Startup downloads only a 65-byte checksum, never the installer.
  # The short timeout is deliberately not retried; a slow connection must not block the menu.
  local raw_base=https://raw.githubusercontent.com/KetSpin/node-maintenance/main
  file_hash() {
    sha256sum "$1" | awk '{print $1}'
  }
  remote_hash() {
    local hash
    hash=$(curl -fsSL --connect-timeout 3 --max-time 5 \
      -H 'Cache-Control: no-cache' "$raw_base/install.sha256?v=$(date +%s)" 2>/dev/null) || return 1
    [[ $hash =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$hash"
  }
  download_latest() {
    local file=$1 expected=$2 actual
    say 'Скачивание установщика (на медленном соединении может занять до 3 минут)...'
    curl -fL --progress-bar --connect-timeout 10 --max-time 180 \
      -H 'Cache-Control: no-cache' "$raw_base/install.sh?v=$(date +%s)" -o "$file" || return 1
    [[ -s "$file" ]] || return 1
    actual=$(file_hash "$file") || return 1
    if [[ $actual != "$expected" ]]; then
      say 'Контрольная сумма не совпала. Возможно, репозиторий обновился; повторите позже.'
      return 1
    fi
    bash -n "$file"
  }
  offer_run_now() {
    local reply
    printf '\nАвтоматизация настроена. Запустить обслуживание сейчас (обновления и очистка, без перезагрузки)? [y/N]: ' >&3
    IFS= read -r reply <&3 || return 0
    case "$reply" in
      y|Y|д|Д) bash "$script_path" --run-now || say 'Обслуживание завершилось ошибкой.' ;;
      *) say 'Оставлено только плановое обслуживание.' ;;
    esac
  }
  apply_update() {
    local file=$1
    local -a update_args=()
    # Do not silently reinstall automation explicitly removed by the user.
    if [[ ! -f "$config" ]]; then update_args+=(--launcher-only); fi
    if bash "$file" "${update_args[@]}"; then
      rm -f -- "$file"
      say 'Обновление завершено.'
      exec "$bin" --menu --skip-update-check
    else
      rm -f -- "$file"
      say 'Обновление завершилось ошибкой.'
    fi
  }
  fetch_and_apply_update() {
    local expected=$1 file
    file=$(mktemp) || { say 'Не удалось создать временный файл.'; return 0; }
    if download_latest "$file" "$expected"; then
      apply_update "$file"
    else
      rm -f -- "$file"
      say 'Не удалось скачать или проверить обновление. Текущая версия не изменена.'
    fi
  }
  # A downloaded bootstrap is not the installed launcher. Only a configured
  # installation invoked through its own executable (including the wnm symlink)
  # may trigger an automatic update check. A retained menu after uninstall
  # can still update explicitly via option 5.
  if [[ $check_updates == yes && -f "$config" && -f "$bin" && "$script_path" -ef "$bin" ]]; then
    say 'Проверка обновлений установщика...'
    if command -v curl >/dev/null && update_hash=$(remote_hash); then
      if [[ $(file_hash "$bin") == "$update_hash" ]]; then
        say 'Установлена актуальная версия.'
      else
        printf 'Доступно изменение установщика. Обновить сейчас? [y/N]: ' >&3
        if IFS= read -r answer <&3; then
          case "$answer" in
            y|Y|д|Д) fetch_and_apply_update "$update_hash" ;;
            *) say 'Обновление отложено.' ;;
          esac
        fi
      fi
    else
      say 'Не удалось проверить обновления; меню доступно офлайн.'
    fi
  fi

  while true; do
    base_mode=daily
    base_time=auto
    base_docker=yes
    if [[ -f "$config" ]]; then
      . "$config"
      base_mode=${REBOOT_MODE:-daily}
      base_time=${REBOOT_TIME:-auto}
      base_docker=${DOCKER_ENABLED:-yes}
    fi
    printf '\n\033[1;36m╔══════════════════════════════════════════╗\n'
    printf '║        WAREPN · NODE MAINTENANCE         ║\n'
    printf '╚══════════════════════════════════════════╝\033[0m\n'
    if [[ -f "$config" ]]; then
      printf '  Установлено · reboot: %s · время: %s МСК · Docker: %s\n' "$base_mode" "$base_time" "$base_docker"
    else
      printf '  Автоматизация не установлена · меню доступно\n'
    fi
    printf '\n  1. Быстрая установка / повторный запуск\n'
    printf '  2. Настроить режим, время и Docker\n'
    printf '  3. Состояние системы и таймеров\n'
    printf '  4. Журнал обслуживания\n'
    printf '  5. Обновить установщик с GitHub\n'
    printf '  6. Удалить автоматизацию\n'
    printf '  7. Запустить обслуживание сейчас (без reboot)\n'
    printf '  0. Выход\n\n'
    printf 'Выберите действие: ' >&3
    IFS= read -r choice <&3 || break
    case "$choice" in
      1)
        printf 'Применить текущие настройки (%s, %s МСК, Docker: %s)? [y/N]: ' "$base_mode" "$base_time" "$base_docker" >&3
        IFS= read -r answer <&3 || break
        if [[ $answer == y || $answer == Y || $answer == д || $answer == Д ]]; then
          if bash "$script_path" --reboot "$base_mode" --time "$base_time" "$([[ $base_docker == yes ]] && echo --docker || echo --no-docker)"; then
            offer_run_now
          else
            say 'Установка завершилась ошибкой.'
          fi
        fi
        ;;
      2)
        printf 'Режим: 1 — ежедневно, 2 — при необходимости, 3 — отключить [%s]: ' "$base_mode" >&3
        IFS= read -r answer <&3 || break
        case "$answer" in
          1) selected_mode=daily ;;
          2) selected_mode=required ;;
          3) selected_mode=off ;;
          '') selected_mode=$base_mode ;;
          *) say 'Неизвестный режим.'; continue ;;
        esac
        printf 'Время МСК (HH:MM или auto) [%s]: ' "$base_time" >&3
        IFS= read -r selected_time <&3 || break
        selected_time=${selected_time:-$base_time}
        if [[ $selected_time != auto && ! $selected_time =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
          say 'Введите корректное время HH:MM или auto.'
          continue
        fi
        printf 'Управлять настройками Docker? (y/n) [%s]: ' "$base_docker" >&3
        IFS= read -r answer <&3 || break
        case "$answer" in
          y|Y|д|Д) selected_docker=yes ;;
          n|N|н|Н) selected_docker=no ;;
          '') selected_docker=$base_docker ;;
          *) say 'Введите y или n.'; continue ;;
        esac
        printf 'Применить: reboot=%s, время=%s, Docker=%s? [y/N]: ' "$selected_mode" "$selected_time" "$selected_docker" >&3
        IFS= read -r answer <&3 || break
        if [[ $answer == y || $answer == Y || $answer == д || $answer == Д ]]; then
          args=(--reboot "$selected_mode" --time "$selected_time")
          if [[ $selected_docker == yes ]]; then args+=(--docker); else args+=(--no-docker); fi
          if bash "$script_path" "${args[@]}"; then
            offer_run_now
          else
            say 'Настройка завершилась ошибкой.'
          fi
        fi
        ;;
      3) bash "$script_path" --status || say 'Не удалось получить состояние.' ;;
      4) journalctl -u node-maintenance.service -n 50 --no-pager || say 'Журнал недоступен.' ;;
      5)
        printf 'Скачать свежую версию из main и применить текущие настройки? [y/N]: ' >&3
        IFS= read -r answer <&3 || break
        if [[ $answer == y || $answer == Y || $answer == д || $answer == Д ]]; then
          if update_hash=$(remote_hash); then
            fetch_and_apply_update "$update_hash"
          else
            say 'Не удалось получить контрольную сумму обновления. Повторите позже.'
          fi
        fi
        ;;
      6)
        if [[ ! -f "$config" ]]; then say 'Автоматизация не установлена.'; continue; fi
        printf 'Удалить автоматизацию? [y/N]: ' >&3
        IFS= read -r answer <&3 || break
        if [[ $answer == y || $answer == Y || $answer == д || $answer == Д ]]; then
          if bash "$script_path" --uninstall; then
            say 'Автоматизация удалена. Возвращаемся в главное меню.'
            continue
          fi
          say 'Удаление завершилось ошибкой.'
        fi
        ;;
      7)
        if [[ ! -f "$config" ]]; then say 'Автоматизация не установлена.'; continue; fi
        offer_run_now
        ;;
      0) break ;;
      *) say 'Неизвестный пункт.' ;;
    esac
  done
  exec 3>&-
}

if [[ $action == menu ]]; then
  menu
  exit 0
fi

# An instance lock avoids concurrent installs, uninstalls or maintenance runs.
exec 9>/run/lock/node-maintenance.lock
flock -n 9 || die 'Another node-maintenance operation is running.'

if [[ $action == status ]]; then
  [[ ! -f "$config" ]] || cat "$config"
  systemctl --no-pager --full list-timers --all node-maintenance.timer apt-daily.timer apt-daily-upgrade.timer logrotate.timer
  systemctl --failed --no-pager
  journalctl --disk-usage
  df -h /
  if command -v docker >/dev/null; then
    docker ps --format 'table {{.Names}}\t{{.Status}}' || true
    docker ps -q | xargs -r docker inspect --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} logs={{.HostConfig.LogConfig.Type}}' || true
  fi
  exit 0
fi

if [[ $action == run_now ]]; then
  [[ -f "$config" ]] || die 'Not installed.'
  for apt_unit in apt-daily.service apt-daily-upgrade.service; do
    if systemctl is-active --quiet "$apt_unit"; then
      die "$apt_unit is already running; try again later."
    fi
  done
  say 'Manual maintenance: updating package indexes and applying allowed updates.'
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
  unattended-upgrade
  apt-get -o DPkg::Lock::Timeout=300 autoclean
  journalctl --rotate
  journalctl --vacuum-size=100M --vacuum-time=7d
  logrotate /etc/logrotate.conf
  df -h /
  say 'Maintenance completed. No reboot requested by this command.'
  if [[ -f /run/reboot-required ]]; then
    say 'A package requests a reboot; it will be handled in the configured reboot window.'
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

install_launcher() {
  [[ -f "$0" ]] || die 'Download install.sh to a file before running it.'
  if [[ $(readlink -f "$0") != "$bin" ]]; then
    install -m 0755 "$0" "$bin"
  fi
  if [[ ! -e "$short_bin" && ! -L "$short_bin" ]]; then
    ln -s "$bin" "$short_bin"
  elif [[ ! -L "$short_bin" || $(readlink "$short_bin") != "$bin" ]]; then
    say 'Shortcut wnm already exists; leaving it untouched.'
  fi
}

if [[ $action == launcher_only ]]; then
  install_launcher
  say 'Menu installed. Open with: wnm (or node-maintenance --menu).'
  exit 0
fi

if [[ $action == uninstall || $action == purge ]]; then
  systemctl disable --now node-maintenance.timer || true
  restore_docker
  rm -f "$timer" "$unit" "$config" "$apt_config" "$journal_config"
  if [[ $action == purge ]]; then
    if [[ -L "$short_bin" && $(readlink "$short_bin") == "$bin" ]]; then
      rm -f "$short_bin"
    fi
    rm -f "$bin"
  else
    # Retain/recreate the entry point even when uninstall was launched from a download.
    install_launcher
  fi
  systemctl daemon-reload
  systemctl restart systemd-journald
  say 'Removed maintenance timer and drop-ins. Native APT/logrotate timers and packages remain.'
  if [[ $action == uninstall ]]; then say 'Menu retained: wnm'; fi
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

# Only contact package repositories when a required dependency is missing.
# Installed/held packages still count as installed; never upgrade them just
# because the user changes the maintenance configuration.
ensure_dependencies() {
  local package status
  local -a missing=()
  for package in unattended-upgrades logrotate python3; do
    if status=$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) &&
       [[ $status == installed ]]; then
      continue
    fi
    missing+=("$package")
  done
  if ((${#missing[@]})); then
    say "Missing dependencies: ${missing[*]}. Updating APT index."
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
    apt-get -o DPkg::Lock::Timeout=300 install -y "${missing[@]}"
  else
    say 'All dependencies installed; skipping APT index refresh.'
  fi
}
ensure_dependencies

install -d -m 0700 "$base" "$state"
install -d -m 0755 /etc/systemd/journald.conf.d
install_launcher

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
say "Open the menu with: wnm (or node-maintenance --menu)."
systemctl --no-pager --full list-timers --all node-maintenance.timer

if command -v docker >/dev/null; then
  while IFS= read -r line; do
    case "$line" in
      *" restart=no"|*" restart=on-failure"|*" restart=")
        say "WARNING: container may not start on host reboot: $line" ;;
    esac
  done < <(docker ps -q | xargs -r docker inspect --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}}' || true)
fi
