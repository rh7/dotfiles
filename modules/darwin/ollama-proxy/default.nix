# modules/darwin/ollama-proxy — services.rh7.ollamaProxy (docs/ollama-proxy.md)
#
# An Ollama-compatible API on 127.0.0.1:11434 backed by the owner's LiteLLM:
# OllamaProxy v0.1.0 (./package.nix) as a USER LaunchAgent,
# org.rh7.ollama-proxy. Tools that speak the Ollama HTTP API (e.g. the Python
# `ollama` client) reach the LiteLLM models without a local model.
# The `ollama` CLI does not work against it (rh7/dotfiles#169).
#
# Off by default. Imported on every Mac with sops (mkMac needsSecrets) and
# enabled per host in its hostFile.
#
# - Config: generated here into a store directory that is the process's
#   content root (appsettings.json: listener, backend, models; hostsettings.json:
#   chassis). Mode Explicit: the model list below is served as-is; startup
#   only reads GET /v1/models (free) and sends no paid probe request. The
#   admin UI is off: it has no authentication and rewrites appsettings.json;
#   its port 11435 keeps only /health and /ready, on loopback. AllowedHosts
#   refuses any other Host header (HTTP 400), so a web page cannot reach the
#   proxy through DNS rebinding.
# - Key: the LiteLLM virtual key comes from sops secret
#   ollama_proxy_litellm_key_<hostname> (secrets/secrets.yaml), readable only by
#   the primary user, and reaches the process as an environment variable,
#   never a file in the store. Missing or empty key: the agent exits with a
#   message in ~/Library/Logs/org.rh7.ollama-proxy.log and launchd retries.
# - Port 11434 is Ollama's own default. Activation refuses (./port-check.sh)
#   while another program, i.e. real Ollama, listens there or on 11435.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.rh7.ollamaProxy;
  package = pkgs.callPackage ./package.nix { };
  port = 11434;
  user = config.system.primaryUser;
  secretName = "ollama_proxy_litellm_key_${config.networking.hostName}";
  json = pkgs.formats.json { };

  logging.LogLevel = {
    Default = "Information";
    "Microsoft.AspNetCore" = "Warning";
  };

  appsettings = json.generate "appsettings.json" {
    Logging = logging;
    # ASP.NET Core host filtering; the default "*" accepts any Host header.
    AllowedHosts = "localhost;127.0.0.1";
    OllamaProxy = {
      ListenUrl = "http://127.0.0.1:${toString port}";
      Backends.litellm = {
        BaseUrl = cfg.backendUrl;
        ProviderType = "openai";
        Mode = "Explicit";
        Models = lib.mapAttrsToList (name: m: {
          Name = name;
          SupportsCompletion = !m.embeddings;
          SupportsTools = m.tools;
          SupportsVision = m.vision;
          SupportsEmbeddings = m.embeddings;
          ContextLength = m.contextLength;
        }) cfg.models;
      };
    };
  };

  hostsettings = json.generate "hostsettings.json" {
    Logging = logging;
    # Fail fast on a start failure (e.g. the port is taken); launchd KeepAlive
    # restarts it. "Daemon" would stay up serving nothing until a recycle that
    # only the disabled admin UI can trigger.
    Host.Mode = "Foreground";
    Admin = {
      Enabled = false;
      Url = "http://127.0.0.1:${toString (port + 1)}";
      ApiKeyPersistencePolicy = "EnvironmentOnly";
    };
  };

  configDir = pkgs.linkFarm "ollama-proxy-config" [
    { name = "appsettings.json"; path = appsettings; }
    { name = "hostsettings.json"; path = hostsettings; }
  ];

  launcher = pkgs.writeShellScript "ollama-proxy-launcher" ''
    set -eu
    key_file=${lib.escapeShellArg config.sops.secrets.${secretName}.path}
    if [ ! -r "$key_file" ] || [ ! -s "$key_file" ]; then
      echo "ollama-proxy: LiteLLM key $key_file missing, empty or unreadable (sops secret ${secretName}); see docs/ollama-proxy.md" >&2
      exit 1
    fi
    OllamaProxy__Backends__litellm__ApiKey=$(cat "$key_file")
    export OllamaProxy__Backends__litellm__ApiKey
    cd ${configDir}
    exec ${lib.getExe package}
  '';

  modelType = lib.types.submodule {
    options = {
      tools = lib.mkOption { type = lib.types.bool; default = false; description = "Supports tool calls."; };
      vision = lib.mkOption { type = lib.types.bool; default = false; description = "Accepts images."; };
      embeddings = lib.mkOption { type = lib.types.bool; default = false; description = "Embedding model (no chat)."; };
      contextLength = lib.mkOption { type = lib.types.ints.positive; description = "Context window reported to clients."; };
    };
  };
in
{
  options.services.rh7.ollamaProxy = {
    enable = lib.mkEnableOption "the Ollama-compatible LiteLLM proxy on 127.0.0.1:11434";

    backendUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://llm.rh7lab.com/v1";
      description = "OpenAI-compatible base URL of the LiteLLM proxy (https: the key is sent with every request).";
    };

    models = lib.mkOption {
      type = lib.types.attrsOf modelType;
      # LiteLLM model names (rh7/litellm-config instances/vps-tooling); the
      # virtual key must allow each one.
      default = {
        claude-sonnet-5-5 = { tools = true; vision = true; contextLength = 1000000; };
        claude-haiku-5-5 = { tools = true; vision = true; contextLength = 1000000; };
        text-embedding-3-large = { embeddings = true; contextLength = 8191; };
      };
      description = "Models served, by LiteLLM model name.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = lib.hasPrefix "https://" cfg.backendUrl;
      message = "services.rh7.ollamaProxy.backendUrl must be https://: the LiteLLM key is sent with every request.";
    }];

    sops.secrets.${secretName}.owner = user;

    system.checks.text = lib.mkAfter ''
      ${pkgs.bash}/bin/bash ${./port-check.sh} ${lib.escapeShellArg user} ${toString port} ${toString (port + 1)}
    '';

    launchd.user.agents.ollama-proxy.serviceConfig = {
      Label = "org.rh7.ollama-proxy";
      ProgramArguments = [ "${launcher}" ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "/Users/${user}/Library/Logs/org.rh7.ollama-proxy.log";
      StandardErrorPath = "/Users/${user}/Library/Logs/org.rh7.ollama-proxy.log";
    };
  };
}
