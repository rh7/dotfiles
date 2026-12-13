#!/usr/bin/env bash
# Coverage for modules/darwin/ollama-proxy/port-check.sh, the activation check
# that refuses to switch while real Ollama holds 127.0.0.1:11434 (or anything
# holds 11435). Stub lsof/ps stand in for macOS's: a refusal must name the
# foreign process, our own proxy (any Nix-built version: an upgrade) must
# pass, and an lsof failure must not read as a free port.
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
chmod +x "$T/lsof" "$T/ps"
export OLLAMA_PROXY_LSOF="$T/lsof" OLLAMA_PROXY_PS="$T/ps"

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2] want [$3]"; fi; }
# listeners <port> [<pid> <exe>]...: the listeners on <port>; clears all others.
listeners() {
  rm -f "$T"/pids.* "$T"/exe.* "$T/lsof.rc" "$T/lsof.argv"
  local port=$1; shift; : >"$T/pids.$port"
  while [ $# -gt 0 ]; do echo "$1" >>"$T/pids.$port"; echo "$2" >"$T/exe.$1"; shift 2; done
}
run() { bash "$SCRIPT" 11434 11435 2>"$T/err"; echo $?; }

ours=/nix/store/q9bd97x8w41y4s8iib44vivl6fydjj9z-ollama-proxy-0.1.0/lib/ollama-proxy/OllamaProxy
older=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-ollama-proxy-0.0.9/lib/ollama-proxy/OllamaProxy
wrapper=/nix/store/q9bd97x8w41y4s8iib44vivl6fydjj9z-ollama-proxy-0.1.0/bin/OllamaProxy
launcher=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-ollama-proxy-launcher

echo "ports free"
listeners 11434
check "exit 0" "$(run)" 0
check "asks for TCP listeners on each port only" "$(cat "$T/lsof.argv")" \
  "$(printf '%s\n' "-nP -t -iTCP:11434 -sTCP:LISTEN" "-nP -t -iTCP:11435 -sTCP:LISTEN")"

echo "held by our proxy, also a different version and one shown as the wrapper path"
listeners 11434 501 "$ours" 502 "$older" 503 "$wrapper"
check "exit 0" "$(run)" 0
check "silent" "$(cat "$T/err")" ""

echo "a store path that only looks like ours"
listeners 11434 504 "$launcher"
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
listeners 11434 501 "$ours" 900 /Applications/Ollama.app/Contents/Resources/ollama
check "exit 1" "$(run)" 1
check "only the foreign one named" "$(grep -c 'already in use' "$T/err")" 1

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
