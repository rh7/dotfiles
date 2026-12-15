#!/usr/bin/env bash
# Eval-level check for services.rh7.ollamaProxy (modules/darwin/ollama-proxy,
# docs/ollama-proxy.md). Pins:
#   - exactly the hosts in ENABLED_HOSTS enable it (rouven-m5-pro: one-week
#     trial, rh7/dotfiles#169); every other darwinConfiguration has no
#     org.rh7.ollama-proxy agent;
#   - on each enabled host: the user agent runs one launcher with KeepAlive,
#     the activation checks run ./port-check.sh <primary user> 11434 11435,
#     and the sops secret ollama_proxy_litellm_key_<host> is owned by the
#     primary user;
#   - the generated config listens on loopback 11434 only, accepts only local
#     Host headers, points at the LiteLLM URL, holds no API key, and keeps the
#     admin UI off on loopback.
#
# The JSON is read from the derivations (`nix derivation show`), which
# needs no darwin builder. Run from the repo root (flake-check.yml).
# Exit 0 ok, 1 any failure.
set -euo pipefail

# Add a host here when its host file enables the proxy (docs/ollama-proxy.md).
ENABLED_HOSTS="rouven-m5-pro"
fail=0
bad() { echo "::error::$*"; fail=1; }
setting() {
  jq -c --arg n "$1" '(if has("derivations") then .derivations else . end)
    | [.[] | select(.name == $n)] | if length == 1 then .[0] else error("\($n): \(length) derivations") end
    | (.structuredAttrs // (.env.__json | if . == null then null else fromjson end) // .env).value
    | if type == "string" then fromjson else . end' <<<"$drvs"
}

SUMMARY='c: {
  enabled = c.services.rh7.ollamaProxy.enable or false;
  agent = c.launchd.user.agents ? ollama-proxy;
}'

hosts=$(nix eval --json '.#darwinConfigurations' --apply 'builtins.attrNames' | jq -r '.[]')
[[ -n "$hosts" ]] || { bad "no darwinConfigurations found"; exit 1; }

for h in $hosts; do
  s=$(nix eval --json ".#darwinConfigurations.\"$h\".config" --apply "$SUMMARY")
  if [[ " $ENABLED_HOSTS " == *" $h "* ]]; then
    [[ "$s" == '{"agent":true,"enabled":true}' ]] || bad "$h: expected the proxy enabled, got $s"
  else
    [[ "$s" == '{"agent":false,"enabled":false}' ]] || bad "$h: the proxy is for $ENABLED_HOSTS only, got $s"
  fi
done

# Text is searched inside the evaluation: printing activation text with
# `nix eval --raw` fails on the Linux runner (see check-daily-owned-casks.sh).
for h in $ENABLED_HOSTS; do
  host=".#darwinConfigurations.\"$h\".config"
  d=$(nix eval --json "$host" --apply "c: let
      a = c.launchd.user.agents.ollama-proxy.serviceConfig;
      s = c.sops.secrets.\"ollama_proxy_litellm_key_$h\" or null;
    in {
      label = a.Label;
      args = builtins.length a.ProgramArguments;
      keepAlive = a.KeepAlive;
      portCheck = builtins.match \".*/bash [^ ]+-port-check[.]sh '?\${c.system.primaryUser}'? 11434 11435\\n.*\"
        (builtins.unsafeDiscardStringContext c.system.checks.text) != null;
      secretOwner = if s == null then null else s.owner;
      primaryUser = c.system.primaryUser;
    }")
  jq -e '.label == "org.rh7.ollama-proxy" and .args == 1 and .keepAlive == true' <<<"$d" >/dev/null \
    || bad "$h: launchd agent not as expected: $d"
  jq -e '.portCheck' <<<"$d" >/dev/null || bad "$h: system.checks does not run port-check.sh <primary user> 11434 11435"
  jq -e '.secretOwner != null and .secretOwner == .primaryUser' <<<"$d" >/dev/null \
    || bad "$h: sops secret ollama_proxy_litellm_key_$h missing or not owned by the primary user: $d"

  # The launcher's derivation closure holds the two generated JSON files; the
  # content is the `value` attribute pkgs.formats.json passes to its builder
  # (structured attrs: `structuredAttrs` in newer Nix, `env.__json` in the
  # runner's Nix 2.24).
  launcher_drv=$(nix eval --raw "$host" --apply 'c: builtins.head (builtins.attrNames
    (builtins.getContext (builtins.head c.launchd.user.agents.ollama-proxy.serviceConfig.ProgramArguments)))')
  drvs=$(nix derivation show -r "$launcher_drv^*")
  app=$(setting appsettings.json); hs=$(setting hostsettings.json)
  # Failure messages print the settings with any ApiKey value removed.
  redact='del(.. | objects | .ApiKey?) | tostring'
  jq -e '.AllowedHosts == "localhost;127.0.0.1"
    and .OllamaProxy.ListenUrl == "http://127.0.0.1:11434"
    and .OllamaProxy.Backends.litellm.BaseUrl == "https://llm.rh7lab.com/v1"
    and .OllamaProxy.Backends.litellm.Mode == "Explicit"
    and (.OllamaProxy.Backends.litellm | has("ApiKey") | not)
    and (.OllamaProxy.Backends.litellm.Models | length) > 0' <<<"$app" >/dev/null \
    || bad "$h: appsettings.json not as expected (an ApiKey field fails this too): $(jq -r "$redact" <<<"$app")"
  jq -e '.Admin.Enabled == false and .Admin.Url == "http://127.0.0.1:11435"
    and .Admin.ApiKeyPersistencePolicy == "EnvironmentOnly" and .Host.Mode == "Foreground"' <<<"$hs" >/dev/null \
    || bad "$h: hostsettings.json not as expected: $(jq -r "$redact" <<<"$hs")"
done

[[ $fail -eq 0 ]] || exit 1
echo "ollama-proxy: OK"
