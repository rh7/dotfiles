#!/usr/bin/env bash
# audit-device.sh must not run a LaunchAgent file name as shell code
# (rh7/dotfiles#188), and must not upload a token that sits in a Nix channel
# address or a zsh plugin source (rh7/dotfiles#181).
#
# Runs on Linux CI: HOME is a fixture, `defaults`, `nix` and `nix-channel` are
# stubs, and Python is told that it runs on macOS.
#
# Run: bash scripts/tests/audit-device-hardening.test.sh   (needs python3)
# Fixture file names and addresses are literal text, never expanded.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUDIT="${AUDIT:-$HERE/../audit-device.sh}"
command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 is required" >&2; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/adh.XXXXXX")"
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2] want [$3]"; fi; }
q() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$OUT" "$1"; }

for f in collect_crontabs collect_nix_state collect_shell_env; do
  sed -n "/^$f() {/,/^}/p" "$AUDIT" >>"$T/fns.sh"
  grep -q "^$f() {" "$T/fns.sh" || { echo "FATAL: could not extract $f" >&2; exit 1; }
done
# shellcheck disable=SC1091
source "$T/fns.sh"

BIN="$T/bin"; H="$T/home"; AGENTS="$H/Library/LaunchAgents"; WORK="$T/work"
mkdir -p "$BIN" "$T/py" "$AGENTS" "$WORK"
echo 'import platform; platform.system = lambda: "Darwin"' >"$T/py/sitecustomize.py"
# defaults read PATH: logs the exact arguments, then prints the file. A file
# that contains "unreadable" fails, one that contains "hang" outlives the timeout.
cat >"$BIN/defaults" <<'STUB'
#!/usr/bin/env bash
{ printf '%s' "$#"; printf '|%s' "$@"; printf '\0'; } >>"$DEFAULTS_LOG"
[ "$#" = 2 ] && [ "$1" = read ] || exit 1
grep -q unreadable "$2" && exit 1
grep -q hang "$2" && exec sleep 20
cat "$2"
STUB
cat >"$BIN/crontab" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
cat >"$BIN/nix" <<'STUB'
#!/usr/bin/env bash
[ "$1" = --version ] && echo "nix (Nix) 2.24.9"
STUB
cat >"$BIN/nix-channel" <<'STUB'
#!/usr/bin/env bash
echo "nixpkgs https://nixos.org/channels/nixos-unstable"
echo "private https://user:SECRET_chan_user@example.com/SECRET_chan_path/x.tar.gz?token=SECRET_chan_query#SECRET_chan_frag"
STUB
chmod +x "$BIN"/*
export DEFAULTS_LOG="$T/defaults.log"

run_fn() { (cd "$WORK" && HOME="$H" PYTHONPATH="$T/py" PATH="$BIN:$PATH" "$1"); }

echo "== LaunchAgent file names are data, not shell code (#188) =="
# A command in a name runs in $WORK, so it would leave a file there. File names
# cannot contain a slash.
hostile=(
  'a$(touch pwned1).plist'
  'b;touch pwned2;.plist'
  'c`touch pwned3`.plist'
  'd|touch pwned4|.plist'
  'e&touch pwned5&.plist'
  $'f\ntouch pwned6\n.plist'
  "g';touch pwned7;'.plist"
  'h";touch pwned8;".plist'
  'i>pwned9 .plist'
  '-j k*?[x]{1,2}$HOME\.plist'
)
for n in "${hostile[@]}"; do echo '{ StartInterval = 60; }' >"$AGENTS/$n"; done
OUT="$(run_fn collect_crontabs)"
check "no command from a file name ran" "$(ls -A "$WORK")" ""
check "every such agent is still listed by its name" \
  "$(q 'sorted(d["launchd_scheduled_agents"])')" \
  "$(python3 -c 'import sys; print(sorted(a.replace(".plist","") for a in sys.argv[1:]))' "${hostile[@]}")"
check "defaults got each path as one argument" \
  "$(python3 -c 'import sys; print(sorted(open(sys.argv[1]).read().split("\0")[:-1]))' "$DEFAULTS_LOG")" \
  "$(python3 -c 'import sys; print(sorted("2|read|"+sys.argv[1]+"/"+a for a in sys.argv[2:]))' "$AGENTS" "${hostile[@]}")"

echo "== schedule detection is unchanged =="
rm -rf "$AGENTS"; mkdir -p "$AGENTS"
echo '{ Label = x; StartInterval = 60; }' >"$AGENTS/com.x.interval.plist"
echo '{ StartCalendarInterval = { Hour = 9; }; }' >"$AGENTS/com.x.calendar.plist"
echo '{ RunAtLoad = 1; }' >"$AGENTS/com.x.login.plist"
echo 'StartInterval unreadable' >"$AGENTS/com.x.unreadable.plist"
echo 'StartInterval hang' >"$AGENTS/com.x.hang.plist"
printf '{ Label = "\xff"; StartInterval = 60; }\n' >"$AGENTS/com.x.bytes.plist"
echo '{ StartInterval = 60; }' >"$AGENTS/com.x.other.txt"
OUT="$(run_fn collect_crontabs)"
check "scheduled agents only; a bad file does not hide the others" \
  "$(q 'sorted(d["launchd_scheduled_agents"])')" "['com.x.bytes', 'com.x.calendar', 'com.x.interval']"
rm -f "$BIN/defaults"
if ! command -v defaults >/dev/null 2>&1; then
  OUT="$(run_fn collect_crontabs)"
  check "without defaults the section is still valid" "$(q 'd["user_crontab_count"], "launchd_scheduled_agents" in d')" "(0, False)"
fi

echo "== Nix channel addresses stay on the device (#181) =="
OUT="$(run_fn collect_nix_state)"
check "no channel token" "$(grep -c SECRET <<<"$OUT")" 0
check "no channel list" "$(q '"channels" in d')" False
check "the rest of the section is still there" "$(q 'd["installed"], d["version"]')" "(True, '2.24.9')"

echo "== zsh plugin sources carry no token (#181) =="
# <source in .zshrc><TAB><what may be uploaded>
W='(source withheld)'
cases=(
  "zsh-users/zsh-completions	zsh-users/zsh-completions"
  "'zsh-users/quoted'	zsh-users/quoted"
  "zsh-users/semi;	zsh-users/semi"
  "https://github.com/o/plain	plain"
  "https://github.com/o/dotgit.git	dotgit"
  "https://SECRET_u@github.com/o/user.git	user"
  "https://x:SECRET_p@github.com/o/pass.git/	pass"
  "https://x:SECRET@SECRET_at@github.com/o/twoat	twoat"
  "https://h.example/o/query?private_token=SECRET_q	query"
  "https://h.example/o/slash?t=a/SECRET_q	slash"
  "https://h.example/o/frag.git#SECRET_f	frag"
  "https://h.example/SECRET_path/inpath.git	inpath"
  "\"https://SECRET_u@h.example:8443/o/port.git\"	port"
  "git+ssh://SECRET_u@h.example/o/ssh.git	ssh"
  "git@github.com:o/scp.git	scp"
  "SECRET_u@h.example:scp2	scp2"
  "https://x:SECRET/p@h.example/o/r	$W"
  "https://x:12/SECRET@h.example/o/r	$W"
  "https://x:SECRET?p@h.example/o/r	$W"
  "https://x:a/SECRET#p@h.example/o/r	$W"
  "https://h.example/o/r?u=a@SECRET/r	$W"
  "https://h.example/o/r;token=SECRET	$W"
  "https://h.example/o/%53SECRET	$W"
  "https://h.example/?t=SECRET	$W"
  "https://SECRET_only	$W"
  "https://[SECRET	$W"
  "x:SECRET@h.example:o/r	$W"
  "\$SECRET_VAR/o/r	$W"
  "/home/SECRET/plugin	$W"
)
for c in "${cases[@]}"; do
  printf 'zinit light %s\n' "${c%%$'\t'*}" >"$H/.zshrc"
  OUT="$(run_fn collect_shell_env)"
  check "zinit ${c%%$'\t'*}" "$(q '"|".join(d["zinit_plugins"])')" "${c#*$'\t'}"
done
cat >"$H/.zshrc" <<'RC'
plugins=(git docker)
zinit load https://SECRET_u@h.example/o/one.git
zinit light o/two
zplug "https://x:SECRET_p@h.example/o/three.git"
zplug 'o/four', defer:2
RC
OUT="$(run_fn collect_shell_env)"
check "no token from a full .zshrc" "$(grep -c SECRET <<<"$OUT")" 0
check "all lists are kept" "$(q 'd["zsh_plugins"], d["zinit_plugins"], d["zplug_plugins"]')" \
  "(['git', 'docker'], ['one', 'o/two'], ['three', 'o/four'])"

echo
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
