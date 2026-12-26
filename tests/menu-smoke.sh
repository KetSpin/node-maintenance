#!/usr/bin/env bash
# Exercise the real interactive menu with a fake backend; never mutate the host.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v python3 >/dev/null || { echo 'SKIP: python3 unavailable'; exit 0; }
python3 - <<'PY'
import errno
import os
import pathlib
import pty
import select
import signal
import tempfile
import time

source = pathlib.Path("install.sh").read_text()
menu = source[source.index("menu() {"):source.index("if [[ $action == menu ]]; then")]
# Some sandboxes deny /dev/tty; the fixture already owns a bidirectional PTY.
menu = menu.replace("exec 3<>/dev/tty", "exec 3<&0")
stub = r'''
set -Eeuo pipefail
if (($#)); then
  printf 'MOCK CALL:'
  printf ' %s' "$@"
  printf '\n'
  if [[ $1 == --uninstall ]]; then rm -f "$MOCK_DIR/config"; fi
  exit 0
fi
config=$MOCK_DIR/config
bin=$MOCK_DIR/bin
check_updates=${MOCK_CHECK_UPDATES:-yes}
say() { printf '%s\n' "$*"; }
die() { say "$*"; exit 1; }
sha256sum() {
  if command -v shasum >/dev/null; then shasum -a 256 "$@"; else command sha256sum "$@"; fi
}
curl() {
  local output='' url='' item
  while (($#)); do
    case "$1" in
      -o) output=$2; shift 2 ;;
      https://*) url=$1; shift ;;
      *) shift ;;
    esac
  done
  if [[ $url == *install.sha256* ]]; then
    [[ $MOCK_UPDATE != offline ]] || return 1
    if [[ $MOCK_UPDATE == same ]]; then
      sha256sum "$bin" | awk '{print $1}'
    else
      printf '#!/bin/bash\n# updated\n' | sha256sum | awk '{print $1}'
    fi
    return 0
  fi
  # The full installer must be downloaded only after explicit consent.
  echo 'MOCK FULL DOWNLOAD' >&2
  [[ -n $output ]] || return 1
  if [[ $MOCK_UPDATE == corrupt ]]; then
    printf 'corrupt\n' > "$output"
  else
    printf '#!/bin/bash\n# updated\n' > "$output"
  fi

}
'''

with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    fixture = path / "menu-fixture.sh"
    fixture.write_text(stub + "\n" + menu + "\nmenu\n")

    def run(answers, update="offline", installed=False, check_updates=True, retained=False, bootstrap=False):
        for name in ("config", "bin"):
            (path / name).unlink(missing_ok=True)
        if installed:
            (path / "config").write_text("REBOOT_MODE=daily\nREBOOT_TIME=auto\nDOCKER_ENABLED=yes\n")
        if installed or retained:
            (path / "bin").write_text(fixture.read_text())
        launch = fixture if bootstrap or not (installed or retained) else path / "bin"
        pid, fd = pty.fork()
        if pid == 0:
            os.environ["MOCK_DIR"] = directory
            os.environ["MOCK_UPDATE"] = update
            os.environ["MOCK_CHECK_UPDATES"] = "yes" if check_updates else "no"
            os.execvp("bash", ["bash", str(launch)])
        chunks = []
        deadline = time.monotonic() + 10
        try:
            os.write(fd, answers.encode())
            while time.monotonic() < deadline:
                readable, _, _ = select.select([fd], [], [], 0.1)
                if not readable:
                    continue
                try:
                    chunk = os.read(fd, 65536)
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                chunks.append(chunk)
            else:
                raise TimeoutError("Interactive menu timed out")
            _, status = os.waitpid(pid, 0)
            pid = None
            assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, b"".join(chunks)
            return b"".join(chunks).decode(errors="replace")
        finally:
            os.close(fd)
            if pid is not None:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)

    out = run("2\n2\n05:30\nn\ny\nn\n0\n")
    assert "MOCK CALL: --reboot required --time 05:30 --no-docker" in out, out
    assert "MOCK CALL: --run-now" not in out, out
    out = run("1\ny\ny\n0\n")
    assert "MOCK CALL: --run-now" in out, out
    out = run("1\nn\n2\n1\n99:00\n0\n")
    assert "MOCK CALL:" not in out, out
    # Fresh menu with no automation, even if a stale launcher exists.
    out = run("0\n", update="new", retained=True)
    assert "Проверка обновлений" not in out and "Доступно изменение" not in out, out
    # Starting a downloaded bootstrap must not compare it to an existing launcher.
    out = run("0\n", update="new", installed=True, bootstrap=True)
    assert "Проверка обновлений" not in out and "Доступно изменение" not in out, out
    out = run("0\n", update="new", installed=True, check_updates=False)
    assert "Доступно изменение" not in out and "Проверка обновлений" not in out, out
    out = run("n\n0\n", update="new", installed=True)
    assert "Обновление отложено." in out and "MOCK CALL:" not in out, out
    assert "MOCK FULL DOWNLOAD" not in out, out
    out = run("y\n0\n", update="corrupt", installed=True)
    assert "MOCK FULL DOWNLOAD" in out and "Контрольная сумма не совпала." in out, out
    out = run("0\n", update="same", installed=True)
    assert "Установлена актуальная версия." in out and "MOCK FULL DOWNLOAD" not in out, out
    out = run("0\n", update="offline", installed=True)
    assert "меню доступно офлайн." in out, out
    out = run("6\ny\n0\n", update="same", installed=True)
    assert "MOCK CALL: --uninstall" in out, out
    assert "Автоматизация не установлена" in out, out
    assert out.count("Выберите действие:") >= 2, out
print("Menu smoke tests passed (mock backend, no host changes).")
PY
