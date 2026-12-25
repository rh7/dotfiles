#!/usr/bin/env bash
# Coverage for modules/darwin/ollama-proxy/port-check.sh, the activation check
# that refuses to switch while real Ollama holds 127.0.0.1:11434 (or anything
# holds 11435). Stub lsof/ps/launchctl/id stand in for macOS's: a refusal
# must name the foreign process, the running org.rh7.ollama-proxy job (an
# upgrade) must pass, a hand-started OllamaProxy must not, and an lsof
# failure must not read as a free port.
#
# Run: bash scripts/tests/ollama-proxy-port-check.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../modules/darwin/ollama-proxy/port-check.sh"

T="$(mktemp -d "${TMPDIR:-/tmp}/opcheck.XXXXXX")"
trap 'rm -rf "$T"' EXIT

# Stub lsof: prints the pids in $T/pids.<port> (one per line), exits 1 when
# none, like lsof -t. With $T/lsof.rc, prints $T/lsof.diag to stderr and exits
# with that code instead. Stub ps: `ps -o comm= -p <pid>` prints $T/exe.<pid>.
cat >"$T/lsof" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >>"$T/lsof.argv"
port=\$(printf '%s\n' "\$*" | sed -n 's/.*-iTCP:\([0-9]*\).*/\1/p')
if [ -f "$T/lsof.rc" ]; then cat "$T/lsof.diag" >&2; exit "\$(cat "$T/lsof.rc")"; fi
[ -s "$T/pids.\$port" ] || exit 1
cat "$T/pids.\$port"
STUB
cat >"$T/ps" <<STUB
#!/bin/sh
eval "pid=\\\${\$#}"
cat "$T/exe.\$pid" 2>/dev/null
STUB
# Stub launchctl: `print gui/<uid>/<label>` prints a launchctl-style dump with
# the job's pid from $T/managed, or fails like launchctl for an unknown job.
cat >"$T/launchctl" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >"$T/launchctl.argv"
[ -s "$T/managed" ] || { echo "Could not find service" >&2; exit 113; }
printf 'gui/501/org.rh7.ollama-proxy = {\n\tactive count = 1\n\tpid = %s\n\tstate = running\n}\n' "\$(cat "$T/managed")"
STUB
cat >"$T/id" <<'STUB'
#!/bin/sh
[ "$*" = "-u rouven" ] && echo 501
STUB
chmod +x "$T/lsof" "$T/ps" "$T/launchctl" "$T/id"
export OLLAMA_PROXY_LSOF="$T/lsof" OLLAMA_PROXY_PS="$T/ps" OLLAMA_PROXY_LAUNCHCTL="$T/launchctl" OLLAMA_PROXY_ID="$T/id"

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2] want [$3]"; fi; }
# listeners <port> [<pid> <exe>]...: the listeners on <port>; clears all others.
listeners() {
  rm -f "$T"/pids.* "$T"/exe.* "$T/lsof.rc" "$T/lsof.argv" "$T/managed"
  local port=$1; shift; : >"$T/pids.$port"
  while [ $# -gt 0 ]; do echo "$1" >>"$T/pids.$port"; echo "$2" >"$T/exe.$1"; shift 2; done
}
run() { bash "$SCRIPT" rouven 11434 11435 2>"$T/err"; echo $?; }

ours=/nix/store/q9bd97x8w41y4s8iib44vivl6fydjj9z-ollama-proxy-0.1.0/lib/ollama-proxy/OllamaProxy

echo "ports free"
listeners 11434
check "exit 0" "$(run)" 0
check "asks for TCP listeners on each port only" "$(cat "$T/lsof.argv")" \
  "$(printf '%s\n' "-nP -t -iTCP:11434 -sTCP:LISTEN" "-nP -t -iTCP:11435 -sTCP:LISTEN")"

echo "held by the running org.rh7.ollama-proxy job"
listeners 11434 1501 "$ours"; echo 1501 >"$T/managed"
check "exit 0" "$(run)" 0
check "silent" "$(cat "$T/err")" ""
check "asks launchd for the primary user's job" "$(cat "$T/launchctl.argv")" "print gui/501/org.rh7.ollama-proxy"

echo "the same OllamaProxy started by hand while the job runs elsewhere"
listeners 11434 1502 "$ours"; echo 1501 >"$T/managed"
check "exit 1" "$(run)" 1
grep -q "pid 1502 ($ours)" "$T/err"; check "named" $? 0

echo "the same OllamaProxy started by hand, no job loaded"
listeners 11434 1502 "$ours"
check "exit 1" "$(run)" 1

echo "the health port held by something else"
listeners 11435 600 /usr/local/bin/some-server
check "exit 1" "$(run)" 1
grep -q 'port 11435 is already in use by pid 600 (/usr/local/bin/some-server)' "$T/err"; check "names port, pid and program" $? 0

echo "lsof fails with its own exit code"
listeners 11434; echo 2 >"$T/lsof.rc"; : >"$T/lsof.diag"
check "exit 1, not read as free" "$(run)" 1
grep -q "cannot tell whether port 11434 is free: $T/lsof exited 2" "$T/err"; check "says lsof failed" $? 0

echo "lsof exits 1 with a diagnostic instead of 'nothing found'"
listeners 11434; echo 1 >"$T/lsof.rc"; echo "lsof: can't list processes" >"$T/lsof.diag"
check "exit 1, not read as free" "$(run)" 1
grep -q "exited 1: lsof: can't list processes" "$T/err"; check "shows the diagnostic" $? 0

echo "held by brew ollama"
listeners 11434 777 /opt/homebrew/Cellar/ollama/0.40.22/bin/ollama
check "exit 1" "$(run)" 1
grep -q 'port 11434 is already in use by pid 777 (/opt/homebrew/Cellar/ollama/0.40.22/bin/ollama)' "$T/err"; check "names pid and program" $? 0
grep -q 'brew services stop ollama' "$T/err"; check "says how to stop it" $? 0

echo "OllamaProxy outside the Nix store, and a process gone before ps"
listeners 11434 801 /usr/local/bin/OllamaProxy 802 ""
check "exit 1" "$(run)" 1
grep -q 'pid 801 (/usr/local/bin/OllamaProxy)' "$T/err"; check "foreign OllamaProxy named" $? 0
grep -q 'pid 802 (unknown process)' "$T/err"; check "vanished pid named" $? 0

echo "ours plus Ollama.app on the same port"
listeners 11434 1501 "$ours" 900 /Applications/Ollama.app/Contents/Resources/ollama; echo 1501 >"$T/managed"
check "exit 1" "$(run)" 1
check "only the foreign one named" "$(grep -c 'already in use' "$T/err")" 1

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
