#!/usr/bin/env bash
# Set up OpenCode on any machine to use the local model fleet via LiteLLM.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/rh7/dotfiles/main/scripts/opencode-setup.sh)
#
# Asks for one thing: a LiteLLM virtual key. Needs Tailscale (the gateway is
# tailnet-only). On Nix machines the config already comes from home-manager
# (modules/home/profiles/opencode.nix); this then only writes the key.
set -euo pipefail

RAW="${OPENCODE_SETUP_RAW:-https://raw.githubusercontent.com/rh7/dotfiles/main}"
DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
CFG="$DIR/opencode.json"
KEY="$DIR/litellm.key"
mkdir -p "$DIR"

# 1. Config: keep a home-manager symlink as is; otherwise install the shared one.
if [ -L "$CFG" ] && readlink "$CFG" | grep -q '^/nix/store/'; then
  echo "config: managed by home-manager, left as is"
else
  tmp=$(mktemp)
  curl -fsSL "$RAW/configurations/opencode/opencode.json" -o "$tmp"
  if [ -e "$CFG" ] && ! cmp -s "$tmp" "$CFG"; then
    cp "$CFG" "$CFG.bak-$(date +%Y%m%d%H%M%S)"
    echo "config: old one backed up next to it"
    # Keep this machine's own settings (e.g. "update": "disable", other
    # providers); the fleet provider, default models and schema come from the
    # shared config. Without python3, the shared config replaces the file.
    if command -v python3 >/dev/null && python3 - "$CFG" "$tmp" <<'PY'
import json, sys
old_p, new_p = sys.argv[1], sys.argv[2]
try:
    old = json.load(open(old_p))
except ValueError:
    sys.exit(1)
new = json.load(open(new_p))
merged = dict(old) if isinstance(old, dict) else {}
for k in ("$schema", "model", "small_model"):
    merged[k] = new[k]
prov = dict(merged.get("provider") or {})
prov.update(new["provider"])
merged["provider"] = prov
json.dump(merged, open(new_p, "w"), indent=2)
open(new_p, "a").write("\n")
PY
    then
      echo "config: kept this machine's own settings, added the fleet provider"
    else
      echo "config: could not merge (no python3 or unreadable old file); replaced it, see the backup" >&2
    fi
  fi
  mv "$tmp" "$CFG"
  chmod 644 "$CFG"
  echo "config: $CFG"
fi

# 2. Key: read from the terminal (works under curl | bash too), never echoed.
if [ -s "$KEY" ] && [ "${1:-}" != "--new-key" ]; then
  echo "key: $KEY already set (rerun with --new-key to replace)"
else
  printf 'LiteLLM virtual key: ' >/dev/tty
  IFS= read -rs k </dev/tty
  echo >/dev/tty
  [ -n "$k" ] || { echo "no key entered" >&2; exit 1; }
  ( umask 077; printf '%s' "$k" > "$KEY" )
  chmod 600 "$KEY"
  echo "key: saved to $KEY (mode 600)"
fi

# 3. Check: the gateway answers and lists the models this key may use.
base=$(sed -n 's/.*"baseURL": *"\([^"]*\)".*/\1/p' "$CFG" | head -1)
out=$(mktemp)
code=$(curl -s -m 10 -o "$out" -w '%{http_code}' \
  -H "Authorization: Bearer $(cat "$KEY")" "$base/models" || true)
case "$code" in
  200) echo "gateway: ok, models for this key:"
       grep -o '"id": *"[^"]*"' "$out" | sed 's/.*"\([^"]*\)"$/  \1/' || true ;;
  401|403) echo "gateway: key rejected ($code)" >&2 ;;
  000) echo "gateway: unreachable; is Tailscale up on this machine?" >&2 ;;
  *) echo "gateway: HTTP $code" >&2 ;;
esac
rm -f "$out"

command -v opencode >/dev/null || echo "opencode not installed: brew install opencode, or npm i -g opencode-ai"
echo "done: run 'opencode' (default model litellm/spark-flashnext-think)"
