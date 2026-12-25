{ ... }:

{
  # Ollama-compatible API on 127.0.0.1:11434, backed by LiteLLM
  # (modules/darwin/ollama-proxy, docs/ollama-proxy.md). One-week trial on this
  # host before any other machine (rh7/dotfiles#169).
  services.rh7.ollamaProxy.enable = true;
}
