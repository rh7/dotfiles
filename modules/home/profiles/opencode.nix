# OpenCode wired to the local model fleet through the LiteLLM gateway.
# The config is public and holds no secret: the virtual key lives in
# ~/.config/opencode/litellm.key (mode 600), which OpenCode reads at start.
# Put the key there with scripts/opencode-setup.sh (or by hand).
{ lib, config, ... }:

{
  xdg.configFile."opencode/opencode.json".source = ../../../configurations/opencode/opencode.json;

  # OpenCode refuses to start when a {file:...} reference is missing, so make
  # sure the key file exists. Never overwrite a key that is already there.
  home.activation.opencodeKeyPlaceholder = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    key="${config.xdg.configHome}/opencode/litellm.key"
    if [ ! -e "$key" ]; then
      run mkdir -p "$(dirname "$key")"
      run install -m 600 /dev/null "$key"
      echo "opencode: created empty $key; run scripts/opencode-setup.sh to add the LiteLLM key"
    fi
  '';
}
