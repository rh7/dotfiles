# OllamaProxy: an Ollama API backed by LiteLLM

`services.rh7.ollamaProxy` (`modules/darwin/ollama-proxy/`) runs
[OllamaProxy](https://github.com/LumaCoreTech/OllamaProxy) v0.1.0 on a Mac as
the user LaunchAgent `org.rh7.ollama-proxy`. It serves the Ollama HTTP API on
`http://127.0.0.1:11434`, Ollama's own default address, and forwards every
request to the owner's LiteLLM (`https://llm.rh7lab.com/v1`). A tool that
speaks Ollama can then use the LiteLLM models with no local model and no
change to its settings.

Enabled on `rouven-m5-pro` only, as a one-week trial
(rh7/dotfiles#169; test results in
[the issue comment](https://github.com/rh7/dotfiles/issues/169#issuecomment-7670178088)).

## What works

- Served models: `claude-sonnet-5-5`, `claude-haiku-5-5` (chat, tools,
  images) and `text-embedding-3-large` (embeddings). The list is
  `services.rh7.ollamaProxy.models`; names are LiteLLM model names.
- Works (tested): the Python `ollama` client and plain HTTP: chat, generate,
  tool calls (streaming and not), embed, list, show. Requests need
  `content-type: application/json`.
- Does not work: the `ollama` command-line tool. It first sends `HEAD /`, which
  the proxy answers with 404, and `ollama show` sends the model as `name`,
  which the proxy rejects.
- If LiteLLM is down, a request fails with HTTP 500 (after 7–9 seconds of
  retries in the test).
- Network: the proxy connects only to the LiteLLM URL. Port 11435 is bound on
  loopback for `/health` and `/ready`; the proxy's admin page there is off
  because it has no login. Nothing is sent anywhere else (no telemetry).
- No login on 11434, like Ollama: any program on the Mac can use it. Web pages
  cannot: requests whose `Host` is not `localhost` or `127.0.0.1` get HTTP 400
  (this stops DNS rebinding), and the proxy sends no CORS headers.
- Cost: every chat, generate and embed request is a paid LiteLLM call on the
  host's own virtual key, whose monthly budget LiteLLM enforces. List and show
  are answered by the proxy itself.

Check it on the Mac:

```bash
curl -s http://127.0.0.1:11434/api/tags          # the served models
curl -s http://127.0.0.1:11435/health            # {"status":"ok"}
launchctl print "gui/$(id -u)/org.rh7.ollama-proxy" | head
tail ~/Library/Logs/org.rh7.ollama-proxy.log
```

## The key

The LiteLLM virtual key is the sops secret
`ollama_proxy_litellm_key_<hostname>` in `secrets/secrets.yaml`, installed at
`/run/secrets/…` readable only by the Mac's primary user. The agent passes it
to the proxy as an environment variable; it is never written to the Nix store.
Like every secret in that file, all fleet recipients in `.sops.yaml` can
decrypt it.

The key must allow every served model, plus `/v1/models`: the proxy reads the
model list once at startup. With the key missing or empty, the agent logs that
and exits, and launchd tries again every 10 seconds.

The proxy reads the key when it starts. After changing the key, restart it
and check one request before revoking the old key:

```bash
launchctl kickstart -k "gui/$(id -u)/org.rh7.ollama-proxy"
curl -s http://127.0.0.1:11434/api/chat -H 'content-type: application/json' \
  -d '{"model":"claude-haiku-5-5","messages":[{"role":"user","content":"hi"}],"stream":false}'
```

A host that enables the proxy does not build until its key is in
`secrets/secrets.yaml` (sops-nix: `secret ollama_proxy_litellm_key_<hostname>
... cannot be found`). Add the key first, then enable.

## Real Ollama on the same Mac

Both want port 11434. Activation refuses while another program listens there,
or on 11435 (the proxy's health port), and names it. Only the running
`org.rh7.ollama-proxy` agent passes; an OllamaProxy started by hand is refused
too, because reloading the agent cannot stop it.

```
error: ollama-proxy: port 11434 is already in use by pid 777 (/opt/homebrew/Cellar/ollama/…/bin/ollama).
```

The refusal stops the whole activation, so the nightly update on that Mac
fails the same way until this is fixed. Stop it (`brew services stop ollama`,
or quit Ollama.app) and rebuild, or turn the proxy off. If real Ollama starts
later, whichever started first keeps the port; the proxy retries every 10
seconds.

## Turn it off

In one change, delete `services.rh7.ollamaProxy.enable = true;` from the
host's file (`configurations/macos/rouven-m5-pro.nix`) and the host from
`ENABLED_HOSTS` in `scripts/ci/check-ollama-proxy.sh`; then rebuild.
nix-darwin unloads the agent. Check that it is gone:

```bash
launchctl print "gui/$(id -u)/org.rh7.ollama-proxy"   # should fail: not found
ls ~/Library/LaunchAgents/org.rh7.ollama-proxy.plist  # should not exist
```

If either is still there (nix-darwin skips the cleanup when the host has no
user agent left), remove it by hand:
`launchctl bootout "gui/$(id -u)/org.rh7.ollama-proxy"; rm ~/Library/LaunchAgents/org.rh7.ollama-proxy.plist`.
Afterwards, delete the host's key from `secrets/secrets.yaml` and revoke it in
LiteLLM.

## Add a machine

1. Owner: mint a LiteLLM virtual key for the host, with a monthly budget, and
   add it to `secrets/secrets.yaml` (`sops secrets/secrets.yaml`) as
   `ollama_proxy_litellm_key_<hostname>`.
2. The host needs sops (mkMac `needsSecrets`, the default) and its own host
   file (mkMac `hostFile`, `configurations/macos/<hostname>.nix`). In that
   file: `services.rh7.ollamaProxy.enable = true;`.
3. Add the host to `ENABLED_HOSTS` in `scripts/ci/check-ollama-proxy.sh`; the
   flake check fails for any other host that enables the proxy.
4. Stop real Ollama on that Mac, then rebuild.

## Upgrading OllamaProxy

`modules/darwin/ollama-proxy/package.nix` pins the release tag. To move it:
change `rev`, `version` and `hash`, regenerate `deps.json` with the command in
that file's header (run it on a Mac, from the repo root), bring the NuGet lines
in `scripts/ci/darwin-cache-allowlist.txt` in step with `deps.json`, and
repeat the client checks from rh7/dotfiles#169. Do not pin upstream `main` at
68043d35: it crashes at startup.
