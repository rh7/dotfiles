#!/usr/bin/env bash
# Activation check for modules/darwin/ollama-proxy: refuse to activate while
# something other than OllamaProxy listens on one of its ports (11434: real
# Ollama, from `ollama serve`, `brew services start ollama` or Ollama.app;
# 11435: its health listener). Runs as root in nix-darwin's system.checks,
# before any launchd agent is (re)loaded.
#
# Usage: port-check.sh <port>...
# Exit 0: every port free, or held only by a Nix-built OllamaProxy (any
# version, so an upgrade passes). Exit 1: held by another process, named on
# stderr, or lsof could not tell.
# Test seams: OLLAMA_PROXY_LSOF, OLLAMA_PROXY_PS (scripts/tests/ollama-proxy-port-check.test.sh).
set -euo pipefail

lsof=${OLLAMA_PROXY_LSOF:-/usr/sbin/lsof}
ps=${OLLAMA_PROXY_PS:-/bin/ps}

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
done
if [ "$fail" -ne 0 ]; then
  echo "Stop it first (brew services stop ollama, or quit Ollama.app), or set services.rh7.ollamaProxy.enable = false. See docs/ollama-proxy.md." >&2
fi
exit "$fail"
