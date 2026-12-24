#!/usr/bin/env bash
# Coverage for audit-device.sh's no-argument menu when there is no terminal
# (rh7/dotfiles#112): it leaked "/dev/tty: Device not configured", then printed
# a menu nobody could answer.
#
# Runs the real script in a new session (so /dev/tty cannot be opened) with
# stdin from /dev/null or from a pty. Only the menu path runs — it exits before
# collecting or uploading anything.
#
# Run: bash scripts/tests/audit-device-no-tty.test.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/audit-device.sh"
command -v python3 >/dev/null || { echo "FATAL: needs python3" >&2; exit 1; }
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

pass=0; fail=0
good() { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; printf '      %s\n' "$2"; fail=$((fail+1)); }
check() { if [[ "$2" == "$3" ]]; then good "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
has()   { if grep -qF -- "$2" "$W/out"; then good "$1"; else bad "$1" "$(cat "$W/out")"; fi; }
hasnt() { if grep -qF -- "$2" "$W/out"; then bad "$1" "$(cat "$W/out")"; else good "$1"; fi; }

# run <null|pty> — no controlling terminal; "pty" makes stdin a terminal that
# answers "q". Writes $W/out (stdout+stderr) and $W/rc.
run() {
  python3 - "$1" "$BASH" "$SCRIPT" "$W" <<'PY'
import os, subprocess, sys
kind, bash, script, w = sys.argv[1:]
if kind == "pty":
    master, stdin = os.openpty()
    os.write(master, b"q\n")
else:
    stdin = os.open(os.devnull, os.O_RDONLY)
with open(w + "/out", "wb") as out:
    p = subprocess.run([bash, script], stdin=stdin, stdout=out, stderr=out,
                       start_new_session=True, timeout=30, env={**os.environ, "HOME": w})
with open(w + "/rc", "w") as f:
    f.write(str(p.returncode))
PY
}

echo "no terminal at all"
run null
check "exit 2" "$(cat "$W/rc")" 2
hasnt "no raw /dev/tty error" "/dev/tty"
hasnt "no unanswerable menu" "Choose [1-7, q]"
has "says why" "No terminal"
has "names the non-interactive modes" "--run (upload) | --local (no upload)"

echo ""
echo "no controlling terminal, but stdin is one"
run pty
check "exit 0" "$(cat "$W/rc")" 0
hasnt "the fallback is silent" "/dev/tty"
has "the menu is shown" "Choose [1-7, q]"
has "and answered from stdin" "Bye."

echo ""
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
