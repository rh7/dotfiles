{ config, lib, pkgs, ... }:

let
  primaryUser = config.system.primaryUser;
  primaryHome = "/Users/${primaryUser}";
  auditLabel = "com.rh7.collector-runner";
in

{
  # ── Mac Studio overrides ─────────────────────────────────────────────────
  # AI inference apps are in modules/roles/ai-inference.nix (imported via flake.nix)

  # Application firewall ON with a per-app allow-list (rh7/mac-studio-services#920).
  imports = [ ./mac-studio-firewall.nix ];

  # Lima is the native hypervisor boundary for isolated Linux workloads such as
  # the knowledge VM. Use nixpkgs rather than Homebrew so the reviewed flake.lock
  # pins the version and a nix-darwin generation can roll it back.
  #
  # This installs only the CLI/runtime. VM definitions, mounts, credentials,
  # startup policy, and guest lifecycle belong to the workload repository.
  environment.systemPackages = [
    pkgs.lima
  ];

  # ── Headless fleet audit (rh7/dotfiles#167) ────────────────────────────────────
  # Run without a GUI login. The shared fleet-audit module owns the daemon;
  # these are Studio-only environment, cwd and log-path requirements.
  services.rh7.fleetAudit.scheduler = "system-daemon";
  launchd.daemons.fleet-audit.serviceConfig = {
    EnvironmentVariables = {
      HOME = primaryHome;
      USER = primaryUser;
      LOGNAME = primaryUser;
      PATH = "/etc/profiles/per-user/${primaryUser}/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    };
    WorkingDirectory = primaryHome;
    StandardOutPath = lib.mkForce "${primaryHome}/Library/Logs/${auditLabel}.out.log";
    StandardErrorPath = lib.mkForce "${primaryHome}/Library/Logs/${auditLabel}.err.log";
  };

  # Preserve the old agent verbatim for rollback, stop a loaded gui/501 copy,
  # wait until launchd confirms it is gone, then remove the live plist. The
  # home-manager retirement is a second idempotent guard later in activation.
  # nix-darwin owns the daemon plist, including root:wheel 0644 installation
  # and system-domain bootstrap; no plist is templated here, so any injected
  # values in the old agent remain in the rollback copy.
  system.activationScripts.preActivation.text = lib.mkAfter ''
    ${pkgs.bash}/bin/bash ${../../scripts/mac-studio-fleet-audit-cutover.sh} prepare
  '';

  # ── Studio-only Homebrew boundary ────────────────────────────────────────
  # fleet-member-mac keeps homebrew.enable=false and cleanup remains "none",
  # so `darwin-rebuild switch` installs or removes no casks. This forced list
  # is inventory for drift checks and prevents shared profiles from restoring
  # the 1Password GUI or Dropbox on the Studio. Keep `op` for config-service.
  # Chrome stays until its agent-browser audit; GPG Suite stays until the D3
  # gpg-use audit. Removing either later is a one-line, per-host change here.
  homebrew.casks = lib.mkForce [
    "1password-cli"
    "google-chrome"
    "gpg-suite-no-mail"
  ];

  assertions = [
    {
      assertion = !config.homebrew.enable;
      message = "The Mac Studio must not run Homebrew activation; mac-studio-services owns its imperative apps and services.";
    }
    {
      assertion = config.homebrew.onActivation.cleanup == "none";
      message = "The Mac Studio requires Homebrew cleanup=none so a nix switch cannot surprise-uninstall imperative packages.";
    }
    {
      assertion = lib.all
        (cask: !lib.elem cask (map (c: c.name) config.homebrew.casks))
        [ "1password" "dropbox" ];
      message = "The Mac Studio must not declare the 1Password GUI or Dropbox casks.";
    }
    {
      assertion = !lib.elem "1password-cli" config.dotfiles.homebrew.retiredCasks;
      message = "The Mac Studio must keep 1password-cli (`op`) for config-service.";
    }
  ];

  # The shared macOS zsh block exports the 1Password SSH-agent socket. Replace
  # that small init block on this host: the Studio keeps zoxide and Homebrew on
  # PATH but never advertises a GUI-vault-backed SSH_AUTH_SOCK.
  home-manager.users.${primaryUser}.programs.zsh.initContent = lib.mkForce ''
    # zoxide init
    eval "$(zoxide init zsh)"

    # Homebrew (Apple Silicon)
    eval "$(/opt/homebrew/bin/brew shellenv)"
  '';

  # ── Power: an always-on server (rh7/mac-studio-services#913, #920) ────────
  # Declares what the Studio already runs (pmset -g, 2026-11-15): never sleeps,
  # disks never sleep, comes back by itself after a power cut and answers
  # wake-on-LAN. After that automatic restart it waits at the FileVault unlock
  # for a person (mac-studio-services scripts/power-prep.sh) — the restart is
  # still wanted: it is what makes a remote pre-boot unlock possible at all.
  # Display sleep is left as set by hand.
  #
  # Native nix-darwin options (systemsetup, as root, during activation):
  power.sleep.computer = "never"; # pmset sleep 0
  power.sleep.harddisk = "never"; # pmset disksleep 0
  power.restartAfterPowerFailure = true; # pmset autorestart 1
  networking.wakeOnLan.enable = true; # pmset womp 1 (systemsetup -setWakeOnNetworkAccess)

  # No nix-darwin option for Power Nap: pmset, for every power source (-a).
  # Disable it as declarative server policy even though sleep=0 makes it inert,
  # and keep the host-baseline power check free of avoidable drift. A failure
  # warns instead of aborting the rest of activation.
  system.activationScripts.postActivation.text = ''
    if ! /usr/bin/pmset -a powernap 0; then
      echo "warning: pmset could not set powernap=0 (Power Nap)" >&2
    fi

    # ── FileVault (rh7/mac-studio-services#913): required ON, checked here ──
    # nix cannot turn FileVault on (`fdesetup enable` is interactive and prints
    # the recovery key), so activation only WARNS when it is not On — it never
    # fails, so a rebuild still goes through. The owner enables it by hand:
    # `sudo fdesetup enable`, recovery key to 1Password.
    fv_status=$(/usr/bin/fdesetup status 2>/dev/null || true)
    case "$fv_status" in
      "FileVault is On."*) ;;
      *)
        printf '\e[1;33mwarning: FileVault is not On on this Mac Studio (fdesetup status: %s). Policy: rh7/mac-studio-services#913.\e[0m\n' \
          "''${fv_status%%$'\n'*}" >&2
        ;;
    esac
  '';
}
