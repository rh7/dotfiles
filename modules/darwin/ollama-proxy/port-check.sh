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

# lsof exits 1 when nothing listens.
pids=$("$lsof" -nP -t -iTCP:"$port" -sTCP:LISTEN || true)
fail=0
for pid in $pids; do
  exe=$("$ps" -o comm= -p "$pid" || true)
  case $exe in
    /nix/store/*-ollama-proxy-*/lib/ollama-proxy/OllamaProxy) continue ;;
  esac
  echo "error: ollama-proxy: port $port is already in use by pid $pid (${exe:-unknown process})." >&2
  fail=1
done
if [ "$fail" -ne 0 ]; then
  echo "Stop it first (brew services stop ollama, or quit Ollama.app), or set services.rh7.ollamaProxy.enable = false. See docs/ollama-proxy.md." >&2
fi
exit "$fail"
