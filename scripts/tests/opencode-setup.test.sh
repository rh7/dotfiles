#!/usr/bin/env bash
# Fixture tests for scripts/opencode-setup.sh
#
# Run: ./scripts/tests/opencode-setup.test.sh
#
# Covers the parts that can lose something: an existing hand-made config must
# be backed up and its own settings kept; an existing key must never be replaced
# without --new-key; the key must stay mode 600. The gateway call is pointed
# at an unreachable address, so no network or real key is needed.

set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "ok   $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }

t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
src="$t/src"; mkdir -p "$src/configurations/opencode"
sed 's|"baseURL": "[^"]*"|"baseURL": "http://127.0.0.1:9/v1"|' \
  "$ROOT/configurations/opencode/opencode.json" > "$src/configurations/opencode/opencode.json"
home="$t/home"; dir="$home/.config/opencode"; mkdir -p "$dir"
echo '{"old":true,"update":"disable","provider":{"mine":{"npm":"x"}}}' > "$dir/opencode.json"
printf 'existing-key' > "$dir/litellm.key"; chmod 600 "$dir/litellm.key"

out=$(HOME="$home" XDG_CONFIG_HOME="$home/.config" OPENCODE_SETUP_RAW="file://$src" \
  bash "$ROOT/scripts/opencode-setup.sh" 2>&1); rc=$?

[ $rc -eq 0 ] && ok "exits 0" || bad "exit $rc: $out"
python3 - "$dir/opencode.json" <<'PY' && ok "fleet config merged, own settings kept" || bad "merge wrong: $(cat "$dir/opencode.json")"
import json, sys
c = json.load(open(sys.argv[1]))
assert c["update"] == "disable" and c["old"] is True
assert "mine" in c["provider"] and "litellm" in c["provider"]
assert c["model"] == "litellm/spark-flashnext-think"
PY
ls "$dir"/opencode.json.bak-* >/dev/null 2>&1 && grep -q '"old"' "$dir"/opencode.json.bak-* && ok "old config backed up" || bad "no backup of old config"
[ "$(cat "$dir/litellm.key")" = "existing-key" ] && ok "existing key kept" || bad "existing key replaced"
perm=$(stat -c '%a' "$dir/litellm.key" 2>/dev/null || stat -f '%Lp' "$dir/litellm.key")
[ "$perm" = "600" ] && ok "key mode 600" || bad "key mode $perm"
grep -q 'unreachable' <<<"$out" && ok "reports unreachable gateway" || bad "no unreachable message: $out"

# ── Discovery: a model the key reaches but the shared config does not list ──
if command -v python3 >/dev/null; then
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  cat > "$t/gw.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/v1/models":
            body = {"data": [{"id": "studio-qwen4"}, {"id": "brand-new-local"}]}
        elif self.path == "/v1/model/info":
            body = {"data": [{"model_name": "brand-new-local",
                              "model_info": {"max_input_tokens": 65536, "supports_vision": True}}]}
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
  python3 "$t/gw.py" "$port" & gw=$!
  sleep 1
  sed -i.orig "s|http://127.0.0.1:9/v1|http://127.0.0.1:$port/v1|" "$src/configurations/opencode/opencode.json"
  HOME="$home" XDG_CONFIG_HOME="$home/.config" OPENCODE_SETUP_RAW="file://$src" \
    bash "$ROOT/scripts/opencode-setup.sh" >/dev/null 2>&1
  extra="$dir/opencode.jsonc"
  python3 - "$extra" <<'PY' && ok "new gateway model added to opencode.jsonc" || bad "discovery wrong: $(cat "$extra" 2>/dev/null)"
import json, sys
lines = open(sys.argv[1]).read().split("\n", 1)
assert lines[0].startswith("// written by rh7/dotfiles")
m = json.loads(lines[1])["provider"]["litellm"]["models"]
assert list(m) == ["brand-new-local"], m
assert m["brand-new-local"]["limit"]["context"] == 65536
assert "image" in m["brand-new-local"]["modalities"]["input"]
PY
  echo '{"mine": true}' > "$extra"
  HOME="$home" XDG_CONFIG_HOME="$home/.config" OPENCODE_SETUP_RAW="file://$src" \
    bash "$ROOT/scripts/opencode-setup.sh" >/dev/null 2>&1
  grep -q '"mine"' "$extra" && ok "a user's own opencode.jsonc is left alone" || bad "user's opencode.jsonc overwritten"
  kill "$gw" 2>/dev/null
fi

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
