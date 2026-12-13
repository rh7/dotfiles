#!/usr/bin/env bash
# Activation check for modules/darwin/ollama-proxy: refuse to activate while
# something other than this module's agent listens on one of its ports (11434:
# real Ollama, from `ollama serve`, `brew services start ollama` or
# Ollama.app; 11435: the proxy's health listener). Runs as root in nix-darwin's
# system.checks, before any launchd agent is (re)loaded.
#
# Usage: port-check.sh <user> <port>...
# Exit 0: every port free, or held only by the running org.rh7.ollama-proxy
# job of <user> (an upgrade: activation reloads that job). Exit 1: held by any
# other process, named on stderr (a hand-started OllamaProxy too: reloading
# the job cannot stop it), or lsof could not tell.
# Test seams: OLLAMA_PROXY_{LSOF,PS,LAUNCHCTL,ID} (scripts/tests/ollama-proxy-port-check.test.sh).
set -euo pipefail

lsof=${OLLAMA_PROXY_LSOF:-/usr/sbin/lsof}
ps=${OLLAMA_PROXY_PS:-/bin/ps}
launchctl=${OLLAMA_PROXY_LAUNCHCTL:-/bin/launchctl}
id=${OLLAMA_PROXY_ID:-/usr/bin/id}

user=$1; shift
# The job's pid, if it runs: the launcher execs the proxy, so they share it.
managed=$("$launchctl" print "gui/$("$id" -u "$user")/org.rh7.ollama-proxy" 2>/dev/null \
  | awk '$1 == "pid" && $2 == "=" { print $3; exit }' || true)

fail=0
for port in "$@"; do
  # lsof -t prints one pid per line and exits 1, printing nothing, when
  # nothing listens. Its diagnostics go to the same capture: anything that is
  # not a pid, or another exit code, is not read as "free".
  rc=0
  out=$("$lsof" -nP -t -iTCP:"$port" -sTCP:LISTEN 2>&1) || rc=$?
  if { [ "$rc" -ne 0 ] && { [ "$rc" -ne 1 ] || [ -n "$out" ]; }; } \
    || printf '%s\n' "$out" | grep -qv '^[0-9]*$'; then
    echo "error: ollama-proxy: cannot tell whether port $port is free: $lsof exited $rc: $out" >&2
    exit 1
  fi
  for pid in $out; do
    [ "$pid" = "$managed" ] && continue
    exe=$("$ps" -o comm= -p "$pid" || true)
    echo "error: ollama-proxy: port $port is already in use by pid $pid (${exe:-unknown process})." >&2
    fail=1
  done
done
if [ "$fail" -ne 0 ]; then
  echo "Stop it first (brew services stop ollama, or quit Ollama.app), or set services.rh7.ollamaProxy.enable = false. See docs/ollama-proxy.md." >&2
fi
exit "$fail"
