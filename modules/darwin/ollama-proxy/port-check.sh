#!/usr/bin/env bash
# Activation check for modules/darwin/ollama-proxy: refuse to activate while
# something other than OllamaProxy listens on the Ollama port (real Ollama:
# `ollama serve`, `brew services start ollama`, Ollama.app). Runs as root in
# nix-darwin's system.checks, before any launchd agent is (re)loaded.
#
# Usage: port-check.sh <port>
# Exit 0: port free, or held only by a Nix-built OllamaProxy (any version, so
# an upgrade passes). Exit 1: held by another process, named on stderr.
# Test seams: OLLAMA_PROXY_LSOF, OLLAMA_PROXY_PS (scripts/tests/ollama-proxy-port-check.test.sh).
set -euo pipefail

port=$1
lsof=${OLLAMA_PROXY_LSOF:-/usr/sbin/lsof}
ps=${OLLAMA_PROXY_PS:-/bin/ps}

# lsof exits 1, printing nothing, when nothing listens. Any other failure is
# not read as "free".
rc=0
pids=$("$lsof" -nP -t -iTCP:"$port" -sTCP:LISTEN) || rc=$?
if [ "$rc" -ne 0 ] && { [ "$rc" -ne 1 ] || [ -n "$pids" ]; }; then
  echo "error: ollama-proxy: cannot tell whether port $port is free: $lsof exited $rc." >&2
  exit 1
fi
fail=0
for pid in $pids; do
  # macOS `comm` is argv[0]: the apphost path from the package's wrapper, or
  # the wrapper's own path should it ever keep argv[0].
  exe=$("$ps" -o comm= -p "$pid" || true)
  case $exe in
    /nix/store/*-ollama-proxy-*/lib/ollama-proxy/OllamaProxy) continue ;;
    /nix/store/*-ollama-proxy-*/bin/OllamaProxy) continue ;;
  esac
  echo "error: ollama-proxy: port $port is already in use by pid $pid (${exe:-unknown process})." >&2
  fail=1
done
if [ "$fail" -ne 0 ]; then
  echo "Stop it first (brew services stop ollama, or quit Ollama.app), or set services.rh7.ollamaProxy.enable = false. See docs/ollama-proxy.md." >&2
fi
exit "$fail"
