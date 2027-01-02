# Rouven's Dotfiles

Declarative multi-device setup using **nix-darwin** + **Home Manager** + **NixOS** + **Flakes**.

Role-based module composition — each machine is a thin config that selects a role and optional extras.

## Machines

`flake.nix` is the source of truth; this table mirrors it. Every `mkMac` host
gets sops-nix secrets (`needsSecrets = true`) unless marked otherwise.

| Config | Machine | Role | Extras |
|--------|---------|------|--------|
| `m5-air` | MacBook Air M5 | workstation | `macbook.nix` |
| `rouven-m5-pro` | MacBook Pro M5 (user `rouven`) | workstation | `macbook.nix`, `weekly-update.nix` (staged), `rouven-m5-pro.nix` ([OllamaProxy](docs/ollama-proxy.md) trial) |
| `rouven-air-m2` | MacBook Air M2 | workstation | `macbook.nix` |
| `rouven-air-m3` | MacBook Air M3 | workstation | `macbook.nix` |
| `rouven-pro-m4` | MacBook Pro M4 | workstation | `macbook.nix` |
| `rouvens-mac-mini` → `rouvens-mac-mini-m4` | Mac mini M4 (office) | workstation | `mac-mini-office.nix`, smart-home |
| `rouvens-mac-studio` | Mac Studio | fleet-member (nix owns toolchain, secrets, audit schedule, macOS defaults + `workstation-defaults.nix` + `remote-access.nix` + `software-update.nix` (OS installs owner-scheduled), Lima; Homebrew, apps and Dock layout are imperative) | `mac-studio.nix` (power: never sleep, restart after power failure, wake-on-LAN, Power Nap; FileVault-off warning), `mac-studio-firewall.nix` (application firewall on, per-app allow-list, `rh7-studio-firewall-rules --check`), `fleet-audit.nix` |
| `Kassie-M5-Air13` | MacBook Air M5 (user `kassie`) | personal | `macbook.nix`; `needsSecrets = false` |
| `kassie-mbp-m1` | MacBook Pro M1 Pro, shared (primary user `kassie`, minimal home-manager; Homebrew owned by the admin `rouven` via `homebrew.user`; `rouven` otherwise untouched) | household (adopted in place: firewall + update policy, no user defaults, no Dock, no Remote Login/Screen Sharing management, adopts hand-installed casks) | `kassie-mbp-m1.nix`; `homeProfile = "household"`; `needsSecrets = false` |
| `nixos-vm` | UTM VM (aarch64) | workstation-linux (NixOS) | `vm.nix` |
| `thinkpad` | ThinkPad (x86_64) | workstation-linux (NixOS) | `thinkpad.nix`, `home-assistant.nix` |
| `linux`, `linux-rouven`, `linux-x86` | OrbStack VM / servers | standalone Home Manager | — |
| `omarchy` | Omarchy 4 guest (Arch ARM in UTM) | standalone Home Manager (CLI only) | `omarchy.nix` |
| — (no Nix) | ThinkPad X1 on Omarchy (x86_64, hostname `rouven-thinkpad-omarchy`; live as `omarchy` until renamed) | workstation (Omarchy app profiles) | `configurations/omarchy/hosts/rouven-thinkpad-omarchy.txt` via `scripts/omarchy-apply.sh` — see [Omarchy machines](#omarchy-machines) |
| — (no Nix) | MacBook Air M2, Omarchy / Asahi side of the dual boot (aarch64, hostname `rouven-air-m2-omarchy`; the macOS side is `rouven-air-m2`) | workstation (Omarchy app profiles; `@aarch64` web-app stand-ins) | `configurations/omarchy/hosts/rouven-air-m2-omarchy.txt`, same script |

The Mac mini's attr and hostname become `rouvens-mac-mini-m4` (the live
machine's name) with `chore/326-315-flake-hygiene`; until that merges the flake
attr is `rouvens-mac-mini`. The same PR imports `fleet-audit.nix` for every
`mkMac` host — on `main` today only the Studio imports it.

## Quick Start (new Mac)

The fleet standard is the **official Nix installer**
(`sh <(curl -L https://nixos.org/nix/install) --daemon`), not Determinate.
`scripts/setup.sh` installs it for you. On macOS it must run from a **GUI
session** (Terminal.app locally or via Screen Sharing — not SSH): headless-only
Macs block the `/etc/fstab` write the Nix APFS volume needs.

```bash
# Interactive: Xcode CLI → hostname → official Nix → dotfiles build →
# 1Password → gh auth → Tailscale → fleet registration → daily audit schedule
curl -fsSL https://raw.githubusercontent.com/rh7/dotfiles/main/scripts/setup.sh | bash

# or, from a clone
git clone https://github.com/rh7/dotfiles.git ~/dotfiles && ~/dotfiles/scripts/setup.sh
```

Pick the hostname that matches a `flake.nix` attr — the rebuild selects the
configuration by hostname. **Secrets hosts** (`needsSecrets = true`, every Mac
except `Kassie-M5-Air13` and `kassie-mbp-m1`) cannot decrypt on first activation until the new age
key is a recipient. Until `fix/310-sops-onboarding` merges, `setup.sh` does not
stop for this: it activates anyway, treats the failure as non-fatal and still
prints *Setup Complete* — do the manual recipient step in
[Secrets](docs/device-guide.md#secrets-sops-nix) and rebuild before trusting
the machine. Migrating a Mac that already has apps and settings? Read
[Before migrating an existing Mac](docs/device-guide.md#before-migrating-an-existing-mac)
first.

The repo-root `bootstrap.sh` is legacy: it still installs **Determinate** Nix.
Don't use it for fleet Macs.

## Making Changes

This repo drives a fleet of Macs, so changes go through review rather than
straight to `main`:

```
branch → commit → PR → external review → squash-merge → ./scripts/rebuild.sh
```

**Every non-trivial change gets an external code review before merging** — a
second model reading the diff, asked for a merge verdict. A blocking verdict
blocks the merge; fix and re-review until it approves. Several rounds on one PR
is normal.

This is not ceremony. In the session that produced
[Software Updates](docs/software-updates.md), review blocked the merge eight
times across four PRs and every finding was real — including bugs introduced
while fixing earlier bugs, a security claim overstated from a single
observation, and a flag that silently invalidated the premise a whole design
rested on.

Two rules that make it work:

- **Verify findings against the code rather than accepting them.** Some are
  wrong. A finding that contradicts a deliberate repo convention should be
  recorded as an accepted risk, not silently "fixed".
- **Don't trust your own "verified" either** — check what the evidence actually
  covers. One App Store app upgrading without a sudo prompt does not prove
  `mas` cannot escalate; the binary embeds `/usr/bin/sudo`.

Prefer empirical proof over description: fault-inject (a fake `nix`, `brew` or
`mas` on `PATH` that fails one specific query) and assert exit codes, rather
than asserting a failure path works. `scripts/tests/` holds the fixtures.

Skip review only for genuinely trivial edits — a typo, a comment, one line in a
package list — and say so.

## Daily Usage

```bash
nrs                               # rebuild: sync checkout → audit drift → build → preview diff → confirm → switch
nrs-raw                           # escape hatch: sudo darwin-rebuild switch --flake ~/dotfiles#$(hostname)
./scripts/rebuild.sh --plan-only  # what's pending? no build, no activation, no root
nix flake update --flake ~/dotfiles   # update flake inputs (the `nup` alias omits --flake and is a no-op on current Nix)
dots                              # open dotfiles in Zed
```

### Dev-host OMP settings

The token-plan global settings live in
[`hosts/rhdevvps/omp-settings.json`](hosts/rhdevvps/omp-settings.json).
[`scripts/apply-omp-settings`](scripts/apply-omp-settings) previews or applies
only those keys through `omp config set`, with backup, readback and rollback.
Apply only after merge; seat overlays and model routing stay separately owned.
See [rollout, rollback and adoption evidence](docs/dev-host-omp-settings.md).

### Dev-host Codex CLI model

[`hosts/rhdevvps/codex-settings.toml`](hosts/rhdevvps/codex-settings.toml) owns
only the default top-level Codex CLI `model`, approved under
[the token plan](https://github.com/rh7/repo-management/issues/1209#issuecomment-6985414893).
It is a **fragment, not a replacement** for `~/.codex/config.toml`. Do not copy
it over the live file: reasoning settings, hooks, projects, permissions and
every other key must remain unchanged. It does not change OMP model routing.

Adopt only from clean, merged `main`, with other Codex-config writers quiesced.
The dev host uses the default `~/.codex` directory; `CODEX_HOME` must be unset
so nothing redirects it. Require an existing regular, non-symlink config.

Each step is a shell function you can paste into an interactive session: guards
use `return 1` instead of `exit`, so a failed check does not close the session.
Run backup, then adopt, then rollback (if needed) in the **same shell** so these
variables persist: `codex_config`, `dotfiles_root`, `fragment`, `dotfiles_revision`,
`backup`, `before_model`. Alternatively wrap a step in `bash -c '…'`.

Record the current model and UTC, then make a private full-file backup:

```bash
codex_model_backup() {
  umask 077
  if [ -n "${CODEX_HOME:-}" ]; then
    printf '%s\n' 'CODEX_HOME must be unset' >&2
    return 1
  fi
  codex_config="$HOME/.codex/config.toml"
  if [ ! -f "$codex_config" ] || [ -L "$codex_config" ]; then
    printf '%s\n' 'Require a regular non-symlink ~/.codex/config.toml' >&2
    return 1
  fi
  dotfiles_root="${DOTFILES_ROOT:-$HOME/dotfiles}"
  if [ ! -d "$dotfiles_root/.git" ]; then
    printf '%s\n' 'Dotfiles checkout not found' >&2
    return 1
  fi
  if ! git -C "$dotfiles_root" diff --quiet HEAD --; then
    printf '%s\n' 'Dotfiles checkout must be clean' >&2
    return 1
  fi
  branch="$(git -C "$dotfiles_root" symbolic-ref -q --short HEAD 2>/dev/null)" || {
    printf '%s\n' 'Dotfiles checkout must be on a branch' >&2
    return 1
  }
  if [ "$branch" != main ]; then
    printf '%s\n' 'Dotfiles checkout must be on main' >&2
    return 1
  fi
  dotfiles_revision="$(git -C "$dotfiles_root" rev-parse HEAD)" || return 1
  origin_main="$(git -C "$dotfiles_root" rev-parse origin/main)" || return 1
  if [ "$dotfiles_revision" != "$origin_main" ]; then
    printf '%s\n' 'Dotfiles checkout must match origin/main' >&2
    return 1
  fi
  fragment="$dotfiles_root/hosts/rhdevvps/codex-settings.toml"
  if [ ! -f "$fragment" ]; then
    printf '%s\n' 'Missing tracked Codex model fragment' >&2
    return 1
  fi
  before_model="$(python3 - "$codex_config" <<'PY'
from pathlib import Path
import sys
import tomllib
model = tomllib.loads(Path(sys.argv[1]).read_text()).get("model")
if not isinstance(model, str) or not model:
    raise SystemExit("Expected an existing nonempty model")
print(model)
PY
)" || return 1
  backup="$(mktemp "$HOME/.codex/config.toml.bak-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")" || return 1
  cp -- "$codex_config" "$backup" || return 1
  printf 'Dotfiles revision: %s\nBefore model: %s\nBackup: %s\n' \
    "$dotfiles_revision" "$before_model" "$backup"
}
codex_model_backup
```

Change only the existing top-level `model` assignment to the tracked fragment's
value. The adoption step below rewrites that one line, then parses the backup
and the live file with Python 3.11+ `tomllib` and refuses unless the live config
equals the backup with only `model` replaced. Read the live model back and post
filtered UTC before/after, `dotfiles_revision` and backup path on parent #1209;
never publish the full config or backup. New Codex processes adopt the default;
an explicit model, profile or project override may supersede it. Existing
sessions are not migrated.

```bash
codex_model_adopt() {
  if [ -n "${CODEX_HOME:-}" ]; then
    printf '%s\n' 'CODEX_HOME must be unset' >&2
    return 1
  fi
  if [ -z "${codex_config:-}" ] || [ ! -f "$codex_config" ] || [ -L "$codex_config" ]; then
    printf '%s\n' 'Require a regular non-symlink codex_config' >&2
    return 1
  fi
  if [ -z "${fragment:-}" ] || [ ! -f "$fragment" ]; then
    printf '%s\n' 'Missing fragment; run codex_model_backup first' >&2
    return 1
  fi
  if [ -z "${backup:-}" ] || [ -z "${before_model:-}" ]; then
    printf '%s\n' 'Run codex_model_backup first' >&2
    return 1
  fi
  python3 - "$codex_config" "$backup" "$fragment" <<'PY'
import os
import re
import sys
import tempfile
import tomllib
from pathlib import Path

live_path = Path(sys.argv[1])
backup_path = Path(sys.argv[2])
fragment_path = Path(sys.argv[3])

backup = tomllib.loads(backup_path.read_text())
target_model = tomllib.loads(fragment_path.read_text()).get("model")
if not isinstance(target_model, str) or not target_model:
    raise SystemExit("Fragment must declare a nonempty model string")

text = live_path.read_text()
pattern = re.compile(r'(?m)^model[ \t]*=[ \t]*("[^"]*"|\'[^\']*\')[ \t]*$')
if pattern.search(text) is None:
    raise SystemExit("Expected exactly one top-level model assignment")
new_text, replacements = pattern.subn(
    f'model = "{target_model}"',
    text,
    count=1,
)
if replacements != 1:
    raise SystemExit("Expected exactly one top-level model assignment")

actual = tomllib.loads(new_text)
expected = dict(backup)
expected["model"] = target_model
if actual != expected:
    raise SystemExit("Live config must equal backup with only model replaced")
if actual.get("model") == backup.get("model"):
    raise SystemExit("Model is already at the tracked value")

staging_path = ""
fd = -1
try:
    fd, staging_path = tempfile.mkstemp(
        prefix=f".config.adopt-{live_path.name}.",
        dir=live_path.parent,
        text=True,
    )
    os.chmod(staging_path, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        fd = -1
        handle.write(new_text)
    verified = tomllib.loads(Path(staging_path).read_text())
    if verified != expected:
        raise SystemExit("Staged config failed verification against backup")
    Path(staging_path).replace(live_path)
    staging_path = ""
    print(f"After model: {verified['model']}")
except BaseException:
    if fd != -1:
        os.close(fd)
    if staging_path:
        Path(staging_path).unlink(missing_ok=True)
    raise
PY
}
codex_model_adopt
```

Full-file rollback also requires quiescing all config writers and undoes every
change since the backup. Set `backup`, `before_model`, and `codex_config` to their
recorded values if using another shell. Validate the staged backup before the
atomic rename, then parse and read back the restored model. Refused validation
removes the staging file:

```bash
codex_model_rollback() {
  if [ -n "${CODEX_HOME:-}" ]; then
    printf '%s\n' 'CODEX_HOME must be unset' >&2
    return 1
  fi
  codex_config="${codex_config:-$HOME/.codex/config.toml}"
  if [ ! -f "$codex_config" ] || [ -L "$codex_config" ]; then
    printf '%s\n' 'Require a regular non-symlink ~/.codex/config.toml' >&2
    return 1
  fi
  if [ -z "${backup:-}" ] || [ -z "${before_model:-}" ]; then
    printf '%s\n' 'Set backup and before_model from the recorded adoption output' >&2
    return 1
  fi
  restore="$(mktemp "$HOME/.codex/.config.restore-XXXXXX")" || return 1
  (
    trap 'rm -f -- "$restore"; trap - EXIT INT TERM' EXIT INT TERM
    set -e
    cp -- "$backup" "$restore"
    chmod 600 "$restore"
    python3 - "$restore" "$before_model" <<'PY'
from pathlib import Path
import sys
import tomllib
config = tomllib.loads(Path(sys.argv[1]).read_text())
if not sys.argv[2] or config.get("model") != sys.argv[2]:
    raise SystemExit("Backup model does not match the recorded pre-change model")
PY
    mv -T -- "$restore" "$codex_config"
    trap - EXIT INT TERM
  )
}
codex_model_rollback
```

### Lean OMP coordinator

`omp-coordinator` starts the coordinator role in `~/repo-management` with the
normal OMP profile, auth, model roles, Mnemopi backend, tools, rules, and skills.
Its one process-only overlay replaces `workspace.additionalDirectories` with an
empty list; it does not edit `~/.omp/agent`, select an isolated OMP profile, or
disable skill discovery. Home Manager installs the tracked launcher and overlay.

```bash
omp-coordinator                                  # repo-management only
omp-coordinator --add-dir "$HOME/server-platform" # add the active sibling at launch

# Or add it after launch, before reading or writing that repository:
/add-dir ~/server-platform
```

If repo-management is cloned elsewhere, set `OMP_COORDINATOR_ROOT` to its
absolute path. All other OMP arguments pass through unchanged.

Startup A/B on 2026-09-01 used OMP 18.0.11,
`openai-codex/gpt-5.6-sol:high`, and its 272,000-token window:

| Launch | First-turn input | Window |
|--------|-----------------:|-------:|
| Normal coordinator with seven global sibling roots | 72,450 | 26.64% |
| Lean coordinator, fresh `--no-session` process | 38,682 | 14.22% |

A separate fresh process with `--add-dir "$HOME/server-platform"` read that
sibling's Linux-server scope boundary before any tool call.

The lean probe resolved `workspace.additionalDirectories` to `[]`, retained the
`Portfolio agent guide` repo-management instructions and Mnemopi, and used this
worktree-local invocation (no install or live config mutation):

```bash
OMP_COORDINATOR_CONFIG="$PWD/modules/home/profiles/omp-coordinator.yml" \
OMP_COORDINATOR_ROOT="$HOME/repo-management" \
./scripts/omp-coordinator -p --no-session --mode json --max-time 3m \
  'Do not use tools. From startup instructions only, output exactly: REPO_HEADING=<the H1 heading of the current repository instructions>; ROOTS=<comma-separated additional workspace roots, or none>.'
```

`nrs` is `./scripts/rebuild.sh` (`nrsg` still works as an older name for it).
It runs the drift audit (advisory; only prompts when risky `+` drift is
detected), shows an `nvd` diff of the package closure, and asks for
confirmation before activation. It also holds a single sudo authentication open
for the whole run, so `brew bundle`'s root-requiring casks reuse it rather than
re-prompting once per cask — see `modules/darwin/sudo-rebuild.nix`.

**First run on a fresh Mac.** Before the plan and the build, `rebuild.sh`
checks the three things a freshly-Nix-installed Mac gets wrong and offers to fix
each after one `[y/N]` question (default No; never answered by `--yes`), inside
the run's single authentication: flakes off (append to `/etc/nix/nix.conf`,
restart `nix-daemon`), a Homebrew prefix (or an installed cask's app bundle) not
owned by `homebrew.user` (`chown -R`), and `/etc/bashrc`/`/etc/zshrc` that are stock macOS plus only the
Nix installer block (moved to `*.before-nix-darwin` before any app is replaced,
so nix-darwin's "Unexpected files in /etc" cannot fail activation halfway).
Anything it does not recognise stops the run with the exact manual step;
`--plan-only` just lists them. See the
[household adoption guide](docs/device-guide.md#adopt-kassie-mbp-m1-from-the-owners-account).

**Only merged config gets activated.** With `fix/312-rebuild-merged-only`,
`rebuild.sh` fetches and refuses to activate unless `~/dotfiles` is on `main`,
has a clean tracked tree, and `HEAD == origin/main` — so a machine can no longer
be built from a stale or half-edited checkout while every audit reports it
compliant. To test a branch on one machine deliberately, pass
`--allow-unmerged` (it warns loudly). Before that PR merges, `rebuild.sh` only
runs `git pull --ff-only` on a clean tree and builds whatever is checked out.
When the sync changes `rebuild.sh` itself, the run restarts the updated script
(same arguments, same log, once) before anything is authenticated or changed,
so a fix pulled by the sync applies to that same run.

**`nrs-raw` skips all of that** and switches directly. Reach for it only when
`rebuild.sh` is itself the thing that is broken.

Every `rebuild.sh` run is mirrored to a logfile at
`~/.local/state/dotfiles/rebuild/<host>-<timestamp>.log` (last 20 per host
retained; override the directory with `REBUILD_LOG_DIR`). Useful when
`brew bundle` or activation fails deep in the output — `less -R <log>` or
`grep -i fail <log>` to find what broke. The path is printed at the end of
every run.

A rebuild asks for **one** Touch ID, after showing what it will upgrade — by
default only a curated critical list (browsers, passwords, VPN, messengers);
`--upgrade=all` for everything, `--no-upgrade` for nothing. On
`rouven-m5-pro` only (staged in `flake.nix`), a weekly LaunchAgent
(`weekly-update.nix`) keeps declared Homebrew formulae current on its own.
Neither covers macOS system updates or `flake.lock` — those stay manual, on
purpose.
See **[Software Updates](docs/software-updates.md)** for the full model, the
sudo tradeoff it rests on, and the app-naming traps that have bitten this repo
(there are two unrelated apps called Session, and two different TripMode
builds).

## OpenCode with the local model fleet

OpenCode is configured to reach the local models (both Sparks, the Mac Studio, the Jetson) through the LiteLLM
gateway. The config is shared and holds no secret:
[`configurations/opencode/opencode.json`](configurations/opencode/opencode.json). The only per-machine piece is a
LiteLLM virtual key in `~/.config/opencode/litellm.key` (mode 600).

- **Nix machines:** home-manager installs the config (`modules/home/profiles/opencode.nix`) and creates an empty key
  file. Add the key once by running the script below.
- **Any other machine** (Omarchy, a VM, a borrowed Mac), with Tailscale up:

  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/rh7/dotfiles/main/scripts/opencode-setup.sh)
  ```

  It installs the config (an existing one is backed up and its own settings, such as `"update": "disable"`, are kept), asks for the key without echoing it, and lists the models the key
  may use. Rerun it with `--new-key` to replace the key.

New local models: a key on the gateway's `local-all` group reaches new local models automatically. Rerun the script to
make them show up in OpenCode. It adds any model the key can see that the shared config does not list to
`~/.config/opencode/opencode.jsonc`, a file OpenCode merges with the shared config. The script writes that file only when
it is missing or was written by the script, so it works under home-manager too.

The gateway is reachable only on the tailnet, so the key is useless off it. Revoke a lost machine's key in LiteLLM.

## Structure

```
flake.nix                              # Device registry — all machines defined here
bootstrap.sh                           # Legacy new-Mac setup (installs Determinate Nix) — use scripts/setup.sh

modules/
  common.nix                           # CLI tools + git (Home Manager, all platforms)
  shell/zsh.nix                        # Zsh, starship, aliases, mackup

  darwin/
    defaults.nix                       # base macOS settings for every Mac (guest login off, auto time zone, Touch ID sudo)
    workstation-defaults.nix           # opinionated per-user defaults (dock, finder, keyboard, trackpad) — imported by roles, not household
    remote-access.nix                  # Remote Login + Screen Sharing on — imported by roles, not household
    homebrew.nix                       # Homebrew scaffold (behavior config only)
    restic-backup.nix                  # opt-in daily restic backup -> Studio REST server (mkMac resticBackup = true)
    fleet-launcher.nix                 # /usr/local/libexec/rh7-fleet-launcher: ONE binary for the audit + restic jobs (optional Full Disk Access grant)
    fleet-audit.nix                    # daily audit scheduler: home-manager LaunchAgent (default) or, household, a system LaunchDaemon run as the primary user
    ollama-proxy/                      # opt-in Ollama API on 127.0.0.1:11434 backed by LiteLLM (docs/ollama-proxy.md); hosts enable it in their hostFile
    profiles/                          # Composable app sets (Homebrew casks/brews)
      core.nix                         #   1password, chrome, arc, raycast, tailscale, hex
      dev-apps.nix                     #   cursor, ghostty, zed, orbstack, wezterm
      communication.nix                #   telegram, signal, discord, whatsapp, proton-mail, canary mail
      productivity.nix                 #   notion, linear, superhuman, granola
      ai-tools.nix                     #   claude, chatgpt, ollama, superwhisper
      media.nix                        #   spotify, pocketcasts, vlc
      security.nix                     #   expressvpn, PIA, tripmode
      disk-tools.nix                   #   EVERY Mac (mkMac): dust, dua, ncdu (nixpkgs); mole, grandperspective, pearcleaner, puremac (Homebrew)

  home/profiles/                       # Cross-platform Home Manager profiles
    development.nix                    #   nodejs, python, rust, git-lfs, pre-commit
    editor.nix                         #   Zed editor config (shared across all machines)
    docker.nix                         #   docker-compose (Linux only)
    fleet-audit.nix                    #   daily collector-runner schedule (launchd / systemd timer)

  nixos/
    system.nix                         # NixOS system base (boot, networking, users, cron)
    desktop.nix                        # GNOME desktop, fonts, core apps
    profiles/                          # NixOS app profiles
      communication.nix                #   telegram, slack, signal, discord, zoom
      dev-apps.nix                     #   wezterm, ghostty, zed
      media.nix                        #   spotify, vlc
      productivity.nix                 #   obsidian, notion

  roles/                               # Composable role bundles
    workstation-mac.nix                #   imports all darwin profiles
    workstation-linux.nix              #   imports desktop + all nixos profiles
    fleet-member-mac.nix               #   Mac Studio: toolchain + secrets + audit + workstation-defaults + remote-access + update policy; Homebrew disabled
    ai-inference.nix                   #   lm-studio (not imported by any host today)
    smart-home.nix                     #   sensibo, sonos, homey (Mac Mini)
    personal-mac.nix                   #   lighter setup for non-developers
    household-mac.nix                  #   adopt a shared Mac in place: no user defaults, no Dock, no SSH/Screen Sharing, no new apps

configurations/
  macos/
    home.nix                           # macOS user config (imports dev + editor profiles)
    macbook.nix                        # MacBook-specific overrides
    mac-mini-office.nix                # Mac Mini overrides
    mac-studio.nix                     # Mac Studio overrides (Lima, power settings, FileVault check)
    mac-studio-firewall.nix            # Studio application firewall: on, stealth off, per-app rules (scripts/studio-firewall-rules.sh), re-applied by org.rh7.studio-firewall-rules
    kassie-mbp-m1.nix                  # shared M1 Pro: adopted casks only
    rouven-m5-pro.nix                  # M5 Pro host file: OllamaProxy trial
    home-household.nix                 # minimal home-manager (mkMac homeProfile = "household"): no LaunchAgent, no dotfiles
  nixos/
    home.nix                           # NixOS user config (imports dev + editor + docker + Search Light)
    vm.nix                             # UTM VM hardware
    thinkpad.nix                       # ThinkPad hardware + power mgmt
  linux/
    home.nix                           # Standalone Home Manager (OrbStack/servers)

mackup/
  .mackup.cfg                          # Settings sync config (iCloud)
```

## Adding Software

| What | Where |
|------|-------|
| CLI tool (all machines) | `modules/common.nix` |
| macOS GUI app (all Macs) | Add to the appropriate `modules/darwin/profiles/*.nix` |
| macOS GUI app (Mac App Store only) | Find the ID with `mas search "Name"`, then add `mas_install <ID> "Name"` to the matching profile's `system.activationScripts.postActivation.text` (helper defined in `modules/darwin/mas.nix`) |
| macOS GUI app (one machine) | Add to that machine's `configurations/macos/*.nix` |
| NixOS GUI app | Add to `modules/nixos/profiles/*.nix` |
| Dev tool (all platforms) | `modules/home/profiles/development.nix` |
| New role bundle | Create `modules/roles/your-role.nix`, import profiles |
| New machine | Add entry in `flake.nix` with hostname, role, and extras |
| PWA / web app (all Macs) | Add to [`pwas.txt`](pwas.txt), then `scripts/pwa-apps.sh build --pin` (see [Web Apps](#web-apps-pwas)) |

Nix provides the shared Node runtime via Home Manager. Mutable npm-installed
CLIs use the user-owned `~/.npm-global` prefix rather than `/nix/store`. Native
user installers, including Claude Code, place commands in `~/.local/bin`.
The development profile adds both directories to `PATH`; keep both entries when
changing shell or Home Manager configuration.

## Web Apps (PWAs)

PWAs are declared once in [`pwas.txt`](pwas.txt) and regenerated as real `.app`
launchers on any Mac by [`scripts/pwa-apps.sh`](scripts/pwa-apps.sh) — the
reproducible alternative to Safari's GUI-only *Add to Dock*, whose OS-registered
web apps don't survive Migration Assistant (that's what leaves `?` placeholders in
the Dock on a new machine).

```bash
# pwas.txt — one PWA per line:  Name | https://url | optional/icon.icns
scripts/pwa-apps.sh build --pin          # build every declared PWA + pin to the Dock
scripts/pwa-apps.sh build --engine stub  # zero-toolchain variant (see below)
scripts/pwa-apps.sh list                 # show declared PWAs
scripts/pwa-apps.sh doctor               # check toolchain (pake / rust / dockutil)
```

Two engines, both reproducible from the same manifest:

| Engine | What you get | Cost |
|--------|--------------|------|
| **pake** (default) | native Tauri app — own process, native notifications; fresh login per app | needs Rust + `pake-cli`; slow first build (~min) |
| **stub** | `.app` that opens the URL in a browser `--app` window; reuses your logged-in profile | zero toolchain, instant |

**Fresh Mac:** run `rustup default stable` once (Rust toolchain), then
`scripts/pwa-apps.sh build --pin`. The script auto-installs `pake-cli` into
`~/.npm-global` — self-healing the Nix read-only-npm-prefix `EACCES` — and builds
every PWA. `brew install dockutil` is only needed for `--pin` (Dock pinning);
without it the apps still build, just unpinned. First launch asks you to sign in
once per app (each native app has its own cookie jar).

## Omarchy machines

On an Omarchy machine Omarchy owns the desktop, the packages and the updates;
this repo only declares **which apps** it should carry. Each machine has a host
file, `configurations/omarchy/hosts/<hostname>.txt`, that names profiles
(`base-cli`, `desktop`, `dev`, `comms`, `media`, `web-apps`) in
`configurations/omarchy/profiles/`. The lines are Arch / AUR packages,
Omarchy's own installers and web apps; the format, the profiles and the hosts
are in [`configurations/omarchy/README.md`](configurations/omarchy/README.md).
A machine with no host file gets `hosts/default.txt` (only `base-cli`) and a
warning. Hostnames are `<hardware>-omarchy`; on a dual-boot Mac the macOS side
keeps the Mac's name (`rouven-air-m2` / `rouven-air-m2-omarchy`).
[`scripts/omarchy-apply.sh`](scripts/omarchy-apply.sh) hands whatever is missing
to Omarchy's tools (`omarchy-pkg-add`, `omarchy-pkg-aur-add`, `omarchy-install-*`,
`omarchy-webapp-install`). Additive only — removing a line uninstalls nothing.
No Nix needed.

```bash
git clone https://github.com/rh7/dotfiles ~/dotfiles
~/dotfiles/scripts/omarchy-apply.sh            # plan: what is missing (--host <name> for another machine)
~/dotfiles/scripts/omarchy-apply.sh --apply    # install it (asks for sudo once)
~/dotfiles/scripts/omarchy-apply.sh --install  # once: post-update hook + daily audit timer
```

After `--install`:

- every `omarchy update` ends by fetching `origin/main` and installing anything
  newly listed there (the list is read from the commit, never the working tree);
- a systemd **user** timer (`fleet-audit.timer`, daily, `Persistent=true`)
  runs `scripts/collector-runner.sh`. The runner's own Linux schedule is cron,
  which Omarchy does not ship, so without this the device never re-audited;
  `enroll.sh` and `fleet-fix.sh` recognise this timer as the schedule.

Your own desktop settings stay yours, in `~/.config` (the Omarchy manual's
[Dotfiles](https://omarchy.org/manual/dotfiles/) chapter); this repo does not
manage them.

## Device Management

See **[docs/device-guide.md](docs/device-guide.md)** for the full guide, including:
- Setting up a **brand new** device (`scripts/setup.sh`)
- **Before migrating an existing Mac** — the checklist
- **Adopting an existing Mac in one command** (`scripts/adopt.sh` on the Mac; `scripts/new-host.sh` on an owner machine generates its flake entry from its audit)
- **Fixing dashboard issues on a device** (`scripts/fleet-fix.sh`, dry-run by default)
- Secrets onboarding (age key → `sops-add-host.sh` on an existing recipient)
- **Restic backups** of the policy folders to the Studio (`rh7-restic-backup`, pilot: rouven-m5-pro), plus the folders the owner approved on the dashboard
- **Data inventory** — what important data each Mac holds that nothing backs up (`data_inventory` in the daily audit) and the **optional Full Disk Access** grant that lets the audit and restic see protected folders
- Config service API reference

### Quick Reference

```bash
./scripts/device audit             # interactive audit menu; --local / --save / --run
./scripts/device status            # this device + fleet overview
./scripts/rebuild.sh               # rebuild (= nrs)
./scripts/device secrets           # setup-secrets.sh — only after fix/310-sops-onboarding merges
./scripts/collector-runner.sh --install   # daily audit on any host without com.rh7.collector-runner
curl -fsSL https://raw.githubusercontent.com/rh7/dotfiles/main/scripts/adopt.sh | bash   # adopt this Mac (--dry-run first)
./scripts/new-host.sh <host> --role household --user <daily-user>   # owner: flake entry from the audit (--apply = PR)
curl -fsSL https://config.rh7labs.com/enroll | bash   # enrol a device without a dotfiles clone
./scripts/fleet-fix.sh doctor      # this device's dashboard issues -> fix ids + plans; <fix-id> [--apply] to fix
rh7-restic-backup status           # restic backup (resticBackup hosts): setup | run | status | snapshots | restore-hint
```

Connectivity comes from the **daily audit**, not a heartbeat. Hosts that import
`fleet-audit.nix` get it declaratively (LaunchAgent `com.rh7.collector-runner`;
on household Macs the same label as a system LaunchDaemon running as the daily
user, so it audits whether or not she is logged in;
the integrity-gated pull runner) — on `main` only the Studio; with
`chore/326-315-flake-hygiene` every `mkMac` host. Everything else (other Macs
until then, NixOS, standalone Home Manager) needs `collector-runner.sh
--install` once. The `enroll` short link (`curl -fsSL
https://config.rh7labs.com/enroll | bash`, same one-liner on a non-nix Mac and
on Linux, clone or not) does exactly that: it runs a first gated audit through
`collector-runner.sh` and installs the verified runner schedule
(`com.rh7.collector-runner` LaunchAgent / `# fleet-collector-runner` cron) from
the clone's copy, else a self-installed `~/.cache/fleet-collector/collector-runner.sh`.
Only that runner counts as healthy: a legacy unverified schedule — the
short-link `# fleet-audit` cron line (`curl … config.rh7labs.com/audit … bash`)
or the `com.rh7.audit` LaunchAgent — is migrated by a plain re-run of `enroll`
(no `--force`); `--install` removes that cron line exactly as `audit-device.sh`
wrote it, and retires the legacy agent. An edited or hand-written
`# fleet-audit` job with that host stays: `--install` and `enroll` then fail and
give its line number. With `crontab -e`, delete it if it runs the audit; if not,
take the word `fleet-audit` out of it.

One legacy heartbeat path survives: the `device sync --install` cron runs
`heartbeat.sh` every 30 minutes, which posts role `workstation`. Remove it with
`./scripts/device sync --uninstall` wherever it is installed (`crontab -l |
grep auto-sync`).

### Config drift audit

`scripts/audit-config-drift.sh` compares actual machine state to the declared
nix-darwin config — catches manually-installed casks/apps, dock changes, MAS
apps, and macOS defaults that have drifted from the flake. It does **not** check
Homebrew formulae yet (dotfiles#11), which is why `homebrew.onActivation.cleanup`
stays `"none"` until it does.

**Runs automatically** as Step 2 of `./scripts/rebuild.sh`, so you don't
normally need to invoke it directly. Standalone usage:

```bash
./scripts/audit-config-drift.sh              # audit current host vs declared config
./scripts/audit-config-drift.sh Kassie-M5-Air13  # audit a specific host
./scripts/audit-config-drift.sh --snapshot   # save baseline of all defaults
./scripts/audit-config-drift.sh --diff       # diff current state vs baseline
```

The audit distinguishes three kinds of drift:

- **`+` (risky)** — local state `switch` will overwrite (e.g. manual Dock pins,
  changed defaults). Fold it into the flake first if you want it to survive
  future rebuilds.
- **`-` (benign)** — declared but not yet present locally. `switch` will just
  apply them — no manual changes at risk.
- **`·` (informational)** — installed but not declared (casks, MAS apps,
  unmanaged `/Applications` entries). With `cleanup = "none"` activation keeps
  them; review them when adopting apps into the flake.

`rebuild.sh` only prompts when risky drift is detected; benign and
informational drift proceed silently.

One drift entry is **expected and permanent**: the `tripmode` cask shows as
installed-but-not-declared on `rouven-m5-pro`. Declaring it would hang
activation on every other Mac — see
[Software Updates → Traps](docs/software-updates.md#traps).

The `--snapshot` / `--diff` pair captures things the audit can't enumerate up
front (mouse speed, custom keyboard shortcuts, hidden defaults). Useful when
handing a device to someone else: snapshot before, diff after to fold their
changes back into the flake.

## Settings Sync

**mackup** syncs app preferences via iCloud.

```bash
mackup backup    # on source machine
mackup restore   # on new machine
```

## Related

- [`rh7/rh-device-management`](https://github.com/rh7/rh-device-management) — Private config service, agent registry, fleet orchestration
- [`rhclaw/catalog-agent`](https://github.com/rhclaw/catalog-agent) — Lightweight service discovery agent
- [Device Management Guide](docs/device-guide.md) — Full onboarding and audit workflow
- [OllamaProxy](docs/ollama-proxy.md) — Ollama API backed by LiteLLM: what it is, turning it off, adding a machine
