# lib/browser-packages.nix — the CLI sets of the browser OS (unkernel target).
#
# unkernel (https://github.com/pithings/unkernel) runs an aarch64 Linux in a
# browser tab. rh7/unkernel-lab builds its root file system image from the
# flake outputs packages.aarch64-linux.browser-core{,-full,-node} and
# browser-agent (flake.nix):
# buildEnvs of these lists from this flake's own nixpkgs, so one flake.lock
# update moves the Macs, the Linux hosts and the browser image together.
#
# Both sets start from the Mac CLI set (modules/common.nix, modules/darwin/
# profiles/disk-tools.nix, modules/home/profiles/development.nix), cut down to
# what is worth downloading into a tab: the image is fetched over HTTP, so
# every closure MiB counts. Substitutions against the Mac set, and why:
#   gitMinimal      instead of git: no perl, no python in the closure (git's
#                   closure is ~400 MiB, gitMinimal's ~180 MiB, mostly glibc
#                   and gettext that the rest of the set shares)
#   yq-go           instead of yq: the Go yq, the same tool as the Macs'
#                   Homebrew `yq` (mikefarah); the python yq pulls a second Python
#   tealdeer        instead of tldr: Rust client, same `tldr` command; the
#                   python tldr pulls a second Python
#   one Python      core: python3Minimal (no ssl, zlib, sqlite3, readline,
#                   ctypes; nixpkgs has no python312Minimal, so it is 3.14);
#                   full: python312, the version development.nix pins
#
# Measured in rh7/unkernel-lab (X1c, zstd level 19): core ≈ 97 MB image,
# full ≈ 208 MB; agent: see below.
#
# Used only by those flake outputs: no darwinConfiguration, NixOS or
# home-manager config imports this file.
pkgs:
let
  base = with pkgs; [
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

    # git, docs, agents
    gitMinimal
    tealdeer
    herdr        # agent multiplexer for the terminal (herdr.dev)
  ];
in
{
  # browser-core: the default image (start small; add back when needed).
  core = base ++ [ pkgs.python3Minimal ];

  # browser-core-full: everything core leaves out, kept so nothing is lost.
  # Add these back to `core` when needed (closure MiB each, measured with core):
  #   python312 + uv   full Python (ssl, sqlite3, …) and its package manager (~196 together)
  #   sops, age        sops-nix secret tooling (~67 together)
  #   zellij           terminal multiplexer (~45)
  #   gh               GitHub CLI (~36)
  # Left out of both on purpose (Mac-only or too large for a tab): goose-cli,
  # opencode, restic, supabase-cli, rustup, pre-commit, nvd, nil, nixpkgs-fmt,
  # gnupg, git-lfs, man-db, texinfo, nix-zsh-completions. Node is the separate
  # browser-core-node output (nodejs_22, as development.nix).
  full = base ++ (with pkgs; [ python312 uv sops age zellij gh ]);

  # browser-agent: core plus an agent runtime for the in-tab agent canvas.
  # nodejs_22 (≥ 22.19, as development.nix) for npm-installed agents, and Pi
  # (pi-coding-agent, earendil-works/pi, the npm @earendil-works/pi-coding-agent)
  # as nixpkgs packages it (0.84.2 at this flake.lock). That package runs on its
  # own nodejs (24.x), so this set carries two Nodes; swapping nodejs_22 for
  # `nodejs` would share Pi's.
  agent = base ++ (with pkgs; [ python3Minimal nodejs_22 pi-coding-agent ]);
}
