{
  description = "Rouven's universal Nix setup for Mac and Linux";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-flatpak.url = "github:gmodena/nix-flatpak";
  };

  outputs = { self, nixpkgs, nix-darwin, home-manager, sops-nix, nix-flatpak, ... }:
  let
    # ── Helper: full macOS system config (nix-darwin + home-manager) ─────────
    # Now accepts a `role` module and optional extra modules.
    mkMac = {
      hostname,
      username ? "rouvenheck",
      role ? ./modules/roles/workstation-mac.nix,
      needsSecrets ? true,
      extraModules ? [],
      extraHomeModules ? [],
      # Unattended nightly updates (modules/darwin/fleet-update.nix):
      # null = off, or the channel to follow — "main" (canary) | "fleet/stable".
      autoUpdate ? null,
      # Daily restic backup of the policy folders to the Studio's REST server
      # (modules/darwin/restic-backup.nix). Inert until `rh7-restic-backup setup`.
      resticBackup ? false,
      # Which home-manager config the primary user gets:
      #   "full"      — configurations/macos/home.nix + modules/common.nix: the
      #                 maintainer's shell (zsh/starship/git dotfiles become store
      #                 symlinks), CLI/dev toolchain, Update.command, zed config;
      #   "household" — configurations/macos/home-household.nix: nothing of the
      #                 above, so a daily user's own dotfiles stay untouched.
      # fleet-audit.nix is added in both cases. A switch here, not in the role:
      # roles are nix-darwin modules and cannot REMOVE home-manager imports.
      homeProfile ? "full",
      # The host's OWN configuration file (configurations/macos/<host>.nix),
      # imported like extraModules. Never a shared file (macbook.nix): it is
      # also what a requested deploy's fast lane may apply ahead of the
      # channel (services.rh7.fleetUpdate.fastLaneFile, modules/darwin/
      # fleet-update.nix) — a change there must reach no other host.
      hostFile ? null,
    }:
      assert nixpkgs.lib.assertOneOf "mkMac homeProfile" homeProfile [ "full" "household" ];
      nix-darwin.lib.darwinSystem {
        system = "aarch64-darwin";
        modules = [
          # System-level
          ./modules/darwin/defaults.nix
          # NOTE: the application firewall is NOT global. Client roles import
          # modules/darwin/firewall.nix (on + stealth); the Mac Studio imports
          # configurations/macos/mac-studio-firewall.nix (on + a per-app allow-list
          # for its unsigned servers, rh7/rh-device-management#93).
          ./modules/darwin/homebrew.nix
          ./modules/darwin/mas.nix
          # /etc/rh7/config-service — the fleet's config-service pin.
          ./modules/darwin/config-service-pin.nix
          ./modules/darwin/xcode-license.nix
          ./modules/darwin/fleet-update.nix
          ./modules/darwin/restic-backup.nix
          # The ONE stable launcher the scheduled jobs (audit, restic) start,
          # so one optional Full Disk Access grant per Mac covers both.
          ./modules/darwin/fleet-launcher.nix
          # Which launchd domain runs the daily audit: home-manager's gui
          # LaunchAgent (default) or, on household Macs, a system LaunchDaemon
          # running it as the primary user (services.rh7.fleetAudit.scheduler).
          ./modules/darwin/fleet-audit.nix
          # Disk usage/cleanup tools on EVERY Mac, household included: CLI from
          # nixpkgs (also where Homebrew is off), mole + GUI casks via Homebrew.
          ./modules/darwin/profiles/disk-tools.nix
          # Fleet-wide CLI tools (gh) in the system profile: every Mac, every account.
          ./modules/darwin/profiles/base-cli.nix
          # Owner remote maintenance over SSH (services.rh7.remoteMaintenance):
          # opt-in per host, key-only, tailnet-only. Off unless a host enables it.
          ./modules/darwin/remote-maintenance.nix
          {
            # The attr to build is baked in here, never derived at runtime.
            # Every darwinConfigurations attr below equals its hostname.
            services.rh7.fleetUpdate = {
              enable = autoUpdate != null;
              flakeAttr = hostname;
            } // nixpkgs.lib.optionalAttrs (autoUpdate != null) { channel = autoUpdate; }
              // nixpkgs.lib.optionalAttrs (hostFile != null) {
                fastLaneFile = nixpkgs.lib.removePrefix "./" (nixpkgs.lib.path.removePrefix ./. hostFile);
              };
            # The rewind floor for an auto-updated host's FIRST unattended run:
            # the daemon refuses any channel tip that does not descend from the
            # commit the running generation was built from.
            system.configurationRevision =
              nixpkgs.lib.mkIf (autoUpdate != null) (self.rev or self.dirtyRev or null);
            services.rh7.resticBackup.enable = resticBackup;
          }
          role
          home-manager.darwinModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.backupFileExtension = "hm-backup";
            home-manager.users.${username} = { pkgs, lib, ... }: {
              home.username = lib.mkForce username;
              home.homeDirectory = lib.mkForce "/Users/${username}";
              imports = {
                full = [
                  ./configurations/macos/home.nix  # user config (imports profiles)
                  ./modules/common.nix             # CLI tools + git + shell
                ];
                household = [ ./configurations/macos/home-household.nix ];
              }.${homeProfile} ++ [
                # Declarative daily fleet audit (com.rh7.collector-runner):
                # the gui LaunchAgent, or — with services.rh7.fleetAudit.scheduler
                # = "system-daemon" — nothing but the retirement of that agent.
                # Darwin-only on purpose: mkNixOS/mkLinux hosts don't get it
                # (systemd --user timers need linger — see the module header).
                ./modules/home/profiles/fleet-audit.nix
              ] ++ extraHomeModules;
            };
            networking.hostName = hostname;
            system.primaryUser = username;
            # Timezone is left unmanaged so macOS's "Set automatically using
            # current location" stays in effect — see modules/darwin/defaults.nix
            # which enables auto-timezone in postActivation.
          }
        ] ++ nixpkgs.lib.optionals needsSecrets [
          sops-nix.darwinModules.sops
          ./modules/secrets.nix
          # Off by default; hosts enable it in their hostFile.
          ./modules/darwin/ollama-proxy
        ] ++ nixpkgs.lib.optional (hostFile != null) hostFile
          ++ extraModules;
      };

    # ── Helper: full NixOS system config (NixOS + home-manager) ─────────────
    mkNixOS = {
      hostname,
      system ? "aarch64-linux",
      username ? "rouvenheck",
      role ? ./modules/roles/workstation-linux.nix,
      extraModules ? [],
      extraHomeModules ? [],
    }:
      nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = { inherit username; };
        modules = [
          ./modules/nixos/system.nix
          role
          nix-flatpak.nixosModules.nix-flatpak
          sops-nix.nixosModules.sops
          ./modules/secrets.nix
          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.backupFileExtension = "hm-backup";
            home-manager.users.${username} = { pkgs, ... }: {
              imports = [
                ./configurations/nixos/home.nix
                ./modules/common.nix
              ] ++ extraHomeModules;
            };
            networking.hostName = hostname;
          }
        ] ++ extraModules;
      };

    # ── Helper: Linux (Home Manager standalone — for OrbStack/servers) ──────
    mkLinux = { username ? "rouvenheck", system ? "aarch64-linux", extraModules ? [ ] }:
      home-manager.lib.homeManagerConfiguration {
        pkgs = nixpkgs.legacyPackages.${system};
        extraSpecialArgs = { inherit username; };
        modules = [
          ./configurations/linux/home.nix
          ./modules/common.nix
          {
            home.username = username;
            home.homeDirectory = "/home/${username}";
          }
        ] ++ extraModules;
      };

  in {
    # ── Mac configurations ──────────────────────────────────────────────────
    darwinConfigurations = {
      # ── MacBooks (all use workstation role) ──
      "m5-air" = mkMac {
        hostname = "m5-air";
        autoUpdate = "main";  # canary
        extraModules = [ ./configurations/macos/macbook.nix ];
      };

      "rouven-m5-pro" = mkMac {
        hostname = "rouven-m5-pro";
        username = "rouven";
        autoUpdate = "main";  # canary
        resticBackup = true;  # pilot: restic to the Studio instead of Time Machine
        extraModules = [ ./configurations/macos/macbook.nix ];
        # Staged rollout — validate the weekly updater here for a few weeks
        # before promoting it to modules/common.nix for the whole fleet.
        extraHomeModules = [ ./modules/home/profiles/weekly-update.nix ];
        hostFile = ./configurations/macos/rouven-m5-pro.nix;
      };

      "rouven-air-m2" = mkMac {
        hostname = "rouven-air-m2";
        autoUpdate = "fleet/stable";
        extraModules = [ ./configurations/macos/macbook.nix ];
      };

      "rouven-air-m3" = mkMac {
        hostname = "rouven-air-m3";
        autoUpdate = "fleet/stable";
        extraModules = [ ./configurations/macos/macbook.nix ];
      };

      "rouven-pro-m4" = mkMac {
        hostname = "rouven-pro-m4";
        autoUpdate = "fleet/stable";
        extraModules = [ ./configurations/macos/macbook.nix ];
      };

      # ── Mac Mini (workstation + smart home) ──
      "rouvens-mac-mini-m4" = mkMac {
        hostname = "rouvens-mac-mini-m4";
        extraModules = [
          ./configurations/macos/mac-mini-office.nix
          ./modules/roles/smart-home.nix
        ];
      };

      # ── Mac Studio (fleet member — workloads owned by mac-studio-services) ──
      # Slimmed from server-mac + ai-inference on 2026-08-23: nix keeps the
      # toolchain/secrets/audit layer; Homebrew and apps are imperative, owned
      # by mac-studio-services. See modules/roles/fleet-member-mac.nix.
      "rouvens-mac-studio" = mkMac {
        hostname = "rouvens-mac-studio";
        role = ./modules/roles/fleet-member-mac.nix;
        extraModules = [
          ./configurations/macos/mac-studio.nix
          {
            # Not auto-updated, so mkMac leaves configurationRevision unset.
            # Record the dotfiles commit anyway: `darwin-version --json` then
            # shows the applied commit, which mac-studio-services' read-only
            # baseline check compares against its recorded pin (#920).
            system.configurationRevision = self.rev or self.dirtyRev or null;
          }
        ];
      };

      # ── Kassie's MacBook Air (personal role — lighter setup) ──
      "Kassie-M5-Air13" = mkMac {
        hostname = "Kassie-M5-Air13";
        username = "kassie";
        autoUpdate = "fleet/stable";
        role = ./modules/roles/personal-mac.nix;
        needsSecrets = false;
        extraModules = [
          ./configurations/macos/macbook.nix
          {
            # Owner remote maintenance (modules/darwin/remote-maintenance.nix):
            # kassie is the only account today (admin). Once the owner's own
            # admin account `rouven` exists here, `user = "rouven"` is the whole
            # switch. Remote Login is already on here (personal-mac imports
            # remote-access.nix); the drop-in makes it key-only for that one
            # account, owner keys from tailnet addresses only.
            services.rh7.remoteMaintenance = {
              enable = true;
              user = "kassie";
              authorizedKeys = import ./keys/owner-ssh-keys.nix;
            };
          }
        ];
      };

      # ── Shared household MacBook Pro M1 (adopted in place, NOT wiped) ──
      # primaryUser is the day-to-day user (kassie), like Kassie-M5-Air13: the
      # audit reports her account. She is not logged in every day, so the role
      # runs the daily audit as a SYSTEM LaunchDaemon (as kassie, no login
      # needed) instead of her gui-domain agent. Homebrew is
      # NOT hers: she is a standard user who cannot write /Applications, so the
      # host file sets homebrew.user = "rouven" (the admin maintainer). Home
      # profile "household": her own ~/.zshrc, git config etc. are never
      # replaced. The maintainer's account gets nothing per-user from nix.
      # See modules/roles/household-mac.nix.
      "kassie-mbp-m1" = mkMac {
        hostname = "kassie-mbp-m1";
        username = "kassie";
        autoUpdate = "fleet/stable";
        role = ./modules/roles/household-mac.nix;
        homeProfile = "household";
        needsSecrets = false;
        hostFile = ./configurations/macos/kassie-mbp-m1.nix;
      };
    };

    # ── NixOS configurations ─────────────────────────────────────────────────
    nixosConfigurations = {
      "nixos-vm" = mkNixOS {
        hostname = "nixos-vm";
        system = "aarch64-linux";
        username = "rouven";
        extraModules = [ ./configurations/nixos/vm.nix ];
      };

      "thinkpad" = mkNixOS {
        hostname = "thinkpad";
        system = "x86_64-linux";
        username = "rouven";
        extraModules = [ ./configurations/nixos/thinkpad.nix ];
        # Not in workstation-linux.nix: nixos-vm has no use for a Home Assistant
        # launcher, so this stays host-scoped rather than role-wide.
        extraHomeModules = [ ./modules/home/profiles/home-assistant.nix ];
      };
    };

    # ── Linux (OrbStack VM / servers) ───────────────────────────────────────
    homeConfigurations = {
      "linux" = mkLinux { username = "rouvenheck"; };           # default (OrbStack)
      "linux-rouven" = mkLinux { username = "rouven"; };        # alternate username
      "linux-x86" = mkLinux { username = "rouvenheck"; system = "x86_64-linux"; };
      # Omarchy 4 guest (Arch Linux ARM in UTM) — CLI only; Omarchy owns the desktop.
      "omarchy" = mkLinux { extraModules = [ ./configurations/linux/omarchy.nix ]; };
    };

    # ── Browser OS (unkernel) CLI set ───────────────────────────────────────
    # The package lists are lib/browser-packages.nix (why each package, the
    # substitutions against the Mac set, and what `core` leaves out).
    # rh7/unkernel-lab packs one of these into its aarch64-linux root file
    # system image, e.g. `nix build github:rh7/dotfiles#browser-core`.
    # Nothing else in this flake uses them.
    packages.aarch64-linux =
      let
        pkgs = nixpkgs.legacyPackages.aarch64-linux;
        browser = import ./lib/browser-packages.nix pkgs;
        browserEnv = name: paths: pkgs.buildEnv {
          inherit name paths;
          pathsToLink = [ "/bin" "/share" "/etc" ];
        };
      in {
        browser-core = browserEnv "browser-core" browser.core;
        browser-core-full = browserEnv "browser-core-full" browser.full;
        browser-agent = browserEnv "browser-agent" browser.agent;
      };
  };
}
