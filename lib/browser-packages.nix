# lib/browser-packages.nix — the CLI set of the browser OS (unkernel target).
#
# unkernel (https://github.com/pithings/unkernel) runs an aarch64 Linux in a
# browser tab. rh7/unkernel-lab builds its root file system image from the
# flake outputs packages.aarch64-linux.browser-core / browser-core-node
# (flake.nix), a buildEnv of this list taken from this flake's own nixpkgs, so
# one flake.lock update moves the Macs, the Linux hosts and the browser
# image together.
#
# It is the Mac CLI set (modules/common.nix, modules/darwin/profiles/
# disk-tools.nix, modules/home/profiles/development.nix) cut down to what is
# worth downloading into a tab: the image is fetched over HTTP, so every
# closure MiB counts. Substitutions against the Mac set, and why:
#   gitMinimal  instead of git:       no perl, no python closure (git's full
#               closure is ~400 MiB; gitMinimal's ~180 MiB, mostly glibc and
#               gettext that the rest of the set shares)
#   yq-go       instead of yq:        the Go yq, the same tool as the Macs'
#               Homebrew `yq` (mikefarah); the python yq pulled a second Python
#   tealdeer    instead of tldr:      Rust client, same `tldr` command; the
#               python tldr pulled a second Python
#   python312   only one Python:      the version development.nix pins
#
# Left out on purpose (Mac-only or too large for a tab): goose-cli, opencode,
# restic, supabase-cli, rustup, pre-commit, nvd, nil, nixpkgs-fmt, gnupg,
# git-lfs, man-db, texinfo, nix-zsh-completions. Node is the separate
# browser-core-node output (nodejs_22, as development.nix).
#
# Used only by those flake outputs: no darwinConfiguration, NixOS or
# home-manager config imports this file.
pkgs: with pkgs; [
  # shells and prompt
  bashInteractive
  zsh
  starship
  zoxide
  fzf

  # files and search
  eza
  bat
  fd
  ripgrep
  tree
  dust
  dua
  ncdu

  # data
  jq
  yq-go

  # system and network
  bottom
  htop
  curl
  wget

  # git and GitHub
  gitMinimal
  gh

  # secrets (sops-nix tooling)
  age
  sops

  # docs, terminal
  tealdeer
  zellij
  herdr        # agent multiplexer for the terminal (herdr.dev)

  # Python
  python312
  uv
]
