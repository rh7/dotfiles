# OllamaProxy (github.com/LumaCoreTech/OllamaProxy): an Ollama-compatible HTTP
# API in front of an OpenAI-compatible backend. Built from source at the tag
# v0.1.0. Not `main`: main (68043d35) crashes at startup because no
# IServiceEnvironment is registered (rh7/dotfiles#169).
#
# deps.json is the NuGet lock. Regenerate it after changing `src`, from the
# repo root, with the flake's own nixpkgs:
#   $(nix build --no-link --print-out-paths --impure --expr \
#     '(builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.callPackage ./modules/darwin/ollama-proxy/package.nix {}' \
#     fetch-deps) modules/darwin/ollama-proxy/deps.json
{ lib, buildDotnetModule, dotnetCorePackages, fetchFromGitHub }:

let
  version = "0.1.0";
in
buildDotnetModule {
  pname = "ollama-proxy";
  inherit version;

  src = fetchFromGitHub {
    owner = "LumaCoreTech";
    repo = "OllamaProxy";
    rev = "2cf4b99e2b90563b170febf4630c48c83f8f1e2b"; # v0.1.0
    hash = "sha256-kVD8/uGaSp2hgpWWeBHIXBKfgxvePjC8BvHHkTrN/Tk=";
  };

  projectFile = "src/OllamaProxy/OllamaProxy.csproj";
  nugetDeps = ./deps.json;
  # The -bin SDK and runtime are prebuilt and in cache.nixos.org for
  # aarch64-darwin; the source-built SDK would compile on the Mac.
  dotnet-sdk = dotnetCorePackages.sdk_10_0-bin;
  dotnet-runtime = dotnetCorePackages.aspnetcore_10_0-bin;
  # Upstream builds with TreatWarningsAsErrors. A NuGet advisory published
  # after the tag (GHSA-23fw-v26w-5fgq, the build-only SourceLink dependency
  # Microsoft.Build.Tasks.Git) turns restore into NU1902; offline restore here
  # has no advisory feed anyway.
  dotnetRestoreFlags = [ "-p:NuGetAudit=false" ];
  # MinVer reads the version from git tags; the source tarball has no .git.
  dotnetFlags = [ "-p:MinVerVersionOverride=${version}" ];
  executables = [ "OllamaProxy" ];

  meta = {
    description = "Ollama-compatible API proxy for OpenAI-compatible backends";
    homepage = "https://github.com/LumaCoreTech/OllamaProxy";
    license = lib.licenses.mit;
    platforms = [ "aarch64-darwin" ];
    mainProgram = "OllamaProxy";
  };
}
