#!/usr/bin/env bash
# Coverage for "a human is present" in rebuild.sh:
#
#   - rh7/dotfiles#111: without a terminal the confirmation cannot be read, and
#     that must be said before any work, not after the full build and plan;
#   - rh7/dotfiles#110: --yes without a terminal is refused unless --unattended /
#     DOTFILES_UNATTENDED=1 is given, and no run reuses a sudo timestamp that
#     existed before it.
#
# Part 1 runs the real script in a new session (so /dev/tty cannot be opened).
# DOTFILES_DIR is an empty directory, so a run that gets past the guard stops at
# the missing checkout helper: no git, nix, brew or sudo is reached.
# Part 2 extracts authenticate_once and runs it against a sudo stub.
#
# Run: bash scripts/tests/rebuild-human-present.test.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/rebuild.sh"
command -v python3 >/dev/null || { echo "FATAL: needs python3" >&2; exit 1; }
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/dot" "$W/stubs"

pass=0; fail=0
good() { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; printf '      %s\n' "$2"; fail=$((fail+1)); }
check() { if [[ "$2" == "$3" ]]; then good "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
has()   { if grep -qF -- "$2" "$W/out"; then good "$1"; else bad "$1" "$(cat "$W/out")"; fi; }
hasnt() { if grep -qF -- "$2" "$W/out"; then bad "$1" "$(cat "$W/out")"; else good "$1"; fi; }

# Any sudo call is recorded; Part 1 must make none.
cat >"$W/stubs/sudo" <<'STUB'
#!/bin/bash
# $CRED is the sudo timestamp; `sudo -v` without it is the prompt.
echo "sudo $*" >>"$CALLS"
case "$*" in
  -k) [[ -z "${K_FAILS:-}" ]] || exit 1; rm -f "$CRED" ;;
  "-n true") [[ -n "${NOPASSWD:-}" || -f "$CRED" ]] ;;
  "-n -v") [[ -f "$CRED" ]] ;;
  -v) touch "$CRED" ;;
esac
STUB
chmod +x "$W/stubs/sudo"
export CALLS="$W/calls" CRED="$W/cred"

# run <null|pty|ctty> [VAR=value…] -- [args…]
#   null  no terminal;  pty  stdin is a terminal, /dev/tty still cannot be opened;
#   ctty  /dev/tty can be opened, stdin is not a terminal.
run() {
  : >"$CALLS"
  python3 - "$W" "$BASH" "$SCRIPT" "$@" <<'PY'
import fcntl, os, signal, subprocess, sys, termios
w, bash, script, kind, *rest = sys.argv[1:]
i = rest.index("--")
env = {k: v for k, v in os.environ.items() if k != "DOTFILES_UNATTENDED"}
env.update(HOME=w, DOTFILES_DIR=w + "/dot", REBUILD_LOG_DIR=w + "/logs",
           PATH=w + "/stubs:" + os.environ["PATH"])
env.update(a.split("=", 1) for a in rest[:i])
master, slave = os.openpty()
null = os.open(os.devnull, os.O_RDONLY)
def pre():
    # rebuild.sh logs through a background tee that outlives it for a moment:
    # do not let the session's end hang it up.
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    if kind == "ctty":
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
# A pipe, read to EOF, so that tee has written everything.
p = subprocess.run([bash, script, *rest[i + 1:]], stdin=slave if kind == "pty" else null,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
                   preexec_fn=pre, pass_fds=(slave,), timeout=30, env=env)
with open(w + "/out", "wb") as f:
    f.write(p.stdout)
with open(w + "/rc", "w") as f:
    f.write(str(p.returncode))
PY
}
refused() { # refused <label>
  check "$1: exit 2" "$(cat "$W/rc")" 2
  has "$1: says nothing was done" "Nothing was built or changed."
  hasnt "$1: no raw /dev/tty error" "/dev/tty:"
  hasnt "$1: stops before the run starts" "Safe Nix Rebuild"
  check "$1: no sudo" "$(cat "$CALLS")" ""
}
admitted() { # admitted <label> — reached the first step after the guard
  has "$1: gets past the guard" "Helper not found at $W/dot/scripts/lib/dotfiles-checkout.sh"
}

echo "1a. no --yes: the confirmation needs /dev/tty"
run null --;               refused "no terminal"
has "names --yes --unattended" "--yes --unattended"
run null -- --unattended;  refused "--unattended without --yes"
run ctty --;               admitted "controlling terminal, stdin redirected"

echo ""
echo "1b. --yes: needs a terminal on stdin, or the override"
run null -- --yes;                              refused "--yes, no terminal"
has "names the override" "add --unattended"
run ctty -- --yes;                              refused "--yes, stdin redirected"
run null DOTFILES_UNATTENDED=0 -- --yes;        refused "DOTFILES_UNATTENDED=0"
run pty  -- --yes;                              admitted "--yes at a terminal"
run null -- --yes --unattended;                 admitted "--yes --unattended"
run null DOTFILES_UNATTENDED=1 -- --yes;        admitted "DOTFILES_UNATTENDED=1"

echo ""
echo "1c. modes that activate nothing need no terminal"
run null -- --plan-only;   admitted "--plan-only"
run null -- --build-only;  admitted "--build-only"

echo ""
echo "2. authenticate_once never reuses an earlier timestamp"
sed -n '/^authenticate_once() {$/,/^}$/p' "$SCRIPT" >"$W/auth.sh"
grep -q 'sudo -v' "$W/auth.sh" || { echo "FATAL: could not extract authenticate_once" >&2; exit 1; }
cat >"$W/case.sh" <<'CASE'
set -euo pipefail
info() { echo "$*"; }; ok() { echo "$*"; }; err() { echo "$*"; }
SUDO_AUTHENTICATED=false; SUDO_TOUCHED=false; SUDO_KEEPALIVE_PID=""
trap '[[ -z "$SUDO_KEEPALIVE_PID" ]] || kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
source "$W/auth.sh"
authenticate_once "HINT"
authenticate_once "HINT"
echo "AUTHENTICATED"
CASE
auth() { : >"$CALLS"; env W="$W" PATH="$W/stubs:$PATH" "$@" "$BASH" "$W/case.sh" >"$W/out" 2>&1; echo $? >"$W/rc"; }
prompts() { grep -cx 'sudo -v' "$CALLS" || true; }

touch "$CRED"; auth
check "inherited timestamp: revoked first" "$(head -1 "$CALLS")" "sudo -k"
check "inherited timestamp: prompts once, for this run" "$(prompts)" 1
has "inherited timestamp: then goes on" "AUTHENTICATED"
rm -f "$CRED"; auth
check "no timestamp: prompts once" "$(prompts)" 1
rm -f "$CRED"; auth NOPASSWD=1
check "NOPASSWD: no prompt" "$(prompts)" 0
has "NOPASSWD: goes on" "AUTHENTICATED"
touch "$CRED"; auth K_FAILS=1
check "sudo -k fails: exit 1, not the inherited timestamp" "$(cat "$W/rc")" 1
hasnt "sudo -k fails: does not go on" "AUTHENTICATED"

echo ""
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
