#!/usr/bin/env bash
# Fixture tests for scripts/opencode-setup.sh
#
# Run: ./scripts/tests/opencode-setup.test.sh
#
# Covers the parts that can lose something: an existing hand-made config must
# be backed up, not overwritten; an existing key must never be replaced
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
echo '{"old":true}' > "$dir/opencode.json"
printf 'existing-key' > "$dir/litellm.key"; chmod 600 "$dir/litellm.key"

out=$(HOME="$home" XDG_CONFIG_HOME="$home/.config" OPENCODE_SETUP_RAW="file://$src" \
  bash "$ROOT/scripts/opencode-setup.sh" 2>&1); rc=$?

[ $rc -eq 0 ] && ok "exits 0" || bad "exit $rc: $out"
cmp -s "$dir/opencode.json" "$src/configurations/opencode/opencode.json" && ok "config installed" || bad "config not installed"
ls "$dir"/opencode.json.bak-* >/dev/null 2>&1 && grep -q '"old"' "$dir"/opencode.json.bak-* && ok "old config backed up" || bad "no backup of old config"
[ "$(cat "$dir/litellm.key")" = "existing-key" ] && ok "existing key kept" || bad "existing key replaced"
perm=$(stat -f '%Lp' "$dir/litellm.key" 2>/dev/null || stat -c '%a' "$dir/litellm.key")
[ "$perm" = "600" ] && ok "key mode 600" || bad "key mode $perm"
grep -q 'unreachable' <<<"$out" && ok "reports unreachable gateway" || bad "no unreachable message: $out"

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
