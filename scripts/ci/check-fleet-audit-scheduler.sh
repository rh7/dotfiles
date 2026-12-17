#!/usr/bin/env bash
# Eval-level check: WHICH launchd job runs each Mac's daily audit
# (services.rh7.fleetAudit.scheduler, modules/darwin/fleet-audit.nix).
#
#   headless/household hosts — a SYSTEM LaunchDaemon /Library/LaunchDaemons/
#     com.rh7.collector-runner.plist running the fleet launcher's `audit` job
#     AS the primary user (launchd UserName) daily at 08:17, not at load; the
#     primary user's home-manager declares NO LaunchAgent. Household Macs
#     retire earlier agents during activation; the Studio deliberately waits
#     for its post-switch transactional cutover helper.
#   every other host — unchanged: home-manager's gui LaunchAgent with the same
#     label/program/time, and no such daemon.
#
# Run from the repo root (flake-check.yml). Exit 0 ok, 1 any failure.
set -euo pipefail

# Hosts that explicitly choose the system scheduler. Keep this independent of
# roles: the Studio is host-scoped and must never move a shared fleet role.
SYSTEM_HOSTS="kassie-mbp-m1 rouvens-mac-studio"
LABEL="com.rh7.collector-runner"

fail=0
bad() { echo "::error::$*"; fail=1; }

# One summary per host: the daemon's serviceConfig (or null), the primary
# user's enabled LaunchAgents with their config, and the retirement step.
# shellcheck disable=SC2016 # Nix expression; LABEL is spliced explicitly.
SUMMARY='c: let
  u = c.system.primaryUser;
  hm = c.home-manager.users.${u};
  d = c.launchd.daemons;
  daemons = builtins.filter (n: (d.${n}.serviceConfig.Label or null) == "'"$LABEL"'") (builtins.attrNames d);
  agents = builtins.filter (n: hm.launchd.agents.${n}.enable) (builtins.attrNames hm.launchd.agents);
  act = hm.home.activation;
in {
  user = u;
  scheduler = c.services.rh7.fleetAudit.scheduler;
  preserveForCutover = c.services.rh7.fleetAudit.preserveUserAgentForCutover;
  daemon = if daemons == [ ] then null else
    let s = d.${builtins.head daemons}.serviceConfig; in {
      inherit (s) Label ProgramArguments UserName GroupName StartCalendarInterval RunAtLoad;
      plist = c.environment.launchDaemons ? "'"$LABEL"'.plist";
    };
  agents = map (n: { name = n; inherit (hm.launchd.agents.${n}.config) Label ProgramArguments StartCalendarInterval RunAtLoad; }) agents;
  retire = if act ? retireUserAuditAgent then { inherit (act.retireUserAuditAgent) before after; } else null;
  preserve = if act ? preserveUserAuditAgent then {
    inherit (act.preserveUserAuditAgent) before after data;
  } else null;
  studioContract = {
    environment = if daemons == [ ] then { } else (d.${builtins.head daemons}.serviceConfig.EnvironmentVariables or { });
    workingDirectory = if daemons == [ ] then null else (d.${builtins.head daemons}.serviceConfig.WorkingDirectory or null);
    stdout = if daemons == [ ] then null else (d.${builtins.head daemons}.serviceConfig.StandardOutPath or null);
    stderr = if daemons == [ ] then null else (d.${builtins.head daemons}.serviceConfig.StandardErrorPath or null);
    homebrewEnable = c.homebrew.enable;
    cleanup = c.homebrew.onActivation.cleanup;
    casks = map (x: x.name) c.homebrew.casks;
    zsh = hm.programs.zsh.initContent or "";
    postActivation = c.system.activationScripts.postActivation.text;
  };
}'

hosts=$(nix eval --json '.#darwinConfigurations' --apply 'builtins.attrNames' | jq -r '.[]')
[[ -n "$hosts" ]] || { bad "no darwinConfigurations found"; exit 1; }

for h in $hosts; do
  s=$(nix eval --json ".#darwinConfigurations.\"$h\".config" --apply "$SUMMARY")
  user=$(jq -r .user <<<"$s")
  # Unset launchd keys evaluate to null (Day/Month/Weekday): drop them.
  q() { jq -cS "$1"' | walk(if type == "object" then with_entries(select(.value != null)) else . end)' <<<"$s"; }
  if [[ " $SYSTEM_HOSTS " == *" $h "* ]]; then
    [[ $(q .scheduler) == '"system-daemon"' ]] || bad "$h: scheduler is $(q .scheduler), want system-daemon"
    want=$(jq -cn --arg u "$user" --arg l "$LABEL" '{Label: $l,
      ProgramArguments: ["/usr/local/libexec/rh7-fleet-launcher", "audit"],
      UserName: $u, GroupName: "staff",
      StartCalendarInterval: [{Hour: 8, Minute: 17}], RunAtLoad: false, plist: true}')
    [[ $(q .daemon) == "$(jq -cS . <<<"$want")" ]] \
      || bad "$h: audit daemon is $(q .daemon), want $want"
    [[ $(q .agents) == "[]" ]] || bad "$h: home-manager for $user still declares LaunchAgents: $(q .agents)"
    if [[ "$h" == rouvens-mac-studio ]]; then
      [[ $(q .preserveForCutover) == true && $(q .retire) == null \
        && $(q '.preserve.before | index("setupLaunchAgents") != null') == true \
        && $(q '.preserve.after | index("writeBoundary") != null') == true \
        && $(jq -r '.preserve.data | contains("mac-studio-fleet-audit-cutover.sh") and contains("preserve")' <<<"$s") == true ]] \
        || bad "$h: activation must preserve the agent for transactional cutover, got $(q '{preserveForCutover, retire, preserve}')"
      home="/Users/$user"
      path="/etc/profiles/per-user/$user/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      want_env=$(jq -cn --arg home "$home" --arg user "$user" --arg path "$path" \
        '{HOME: $home, USER: $user, LOGNAME: $user, PATH: $path}')
      [[ $(q .studioContract.environment) == "$(jq -cS . <<<"$want_env")" ]] \
        || bad "$h: daemon environment is $(q .studioContract.environment), want $want_env"
      [[ $(q .studioContract.workingDirectory) == "$(jq -cn --arg x "$home" '$x')" ]] \
        || bad "$h: daemon WorkingDirectory is $(q .studioContract.workingDirectory), want $home"
      [[ $(q .studioContract.stdout) == "$(jq -cn --arg x "$home/Library/Logs/$LABEL.out.log" '$x')" \
        && $(q .studioContract.stderr) == "$(jq -cn --arg x "$home/Library/Logs/$LABEL.err.log" '$x')" ]] \
        || bad "$h: daemon logs must be under $home/Library/Logs"
      [[ $(q .studioContract.homebrewEnable) == false && $(q .studioContract.cleanup) == '"none"' ]] \
        || bad "$h: Homebrew must be disabled with cleanup=none, got $(q '.studioContract | {homebrewEnable, cleanup}')"
      [[ $(q .studioContract.casks) == '["1password-cli","google-chrome","gpg-suite-no-mail"]' ]] \
        || bad "$h: cask inventory is $(q .studioContract.casks)"
      [[ $(jq -r '.studioContract.zsh | contains("SSH_AUTH_SOCK")' <<<"$s") == false ]] \
        || bad "$h: zsh still exports SSH_AUTH_SOCK"
      [[ $(jq -r '.studioContract.postActivation | contains("pmset -a powernap 0")' <<<"$s") == true ]] \
        || bad "$h: postActivation does not enforce powernap 0"
      [[ $(jq -r '.studioContract.postActivation | contains("mac-studio-fleet-audit-cutover.sh") and contains("normalize")' <<<"$s") == true ]] \
        || bad "$h: postActivation does not normalize and verify the installed daemon"
    else
      [[ $(q .preserveForCutover) == false \
        && $(q .preserve) == null \
        && $(q '.retire.before | index("setupLaunchAgents") != null') == true \
        && $(q '.retire.after | index("writeBoundary") != null') == true ]] \
        || bad "$h: retireUserAuditAgent must run after writeBoundary and before setupLaunchAgents, got $(q .retire)"
    fi
    echo "$h: system LaunchDaemon $LABEL as $user at 08:17; no home-manager LaunchAgent"
  else
    [[ $(q .scheduler) == '"user-agent"' ]] || bad "$h: scheduler is $(q .scheduler), want user-agent"
    [[ $(q .daemon) == null ]] || bad "$h: not a system-daemon host but has the audit LaunchDaemon: $(q .daemon)"
    want=$(jq -cn --arg l "$LABEL" '[{name: "fleet-audit", Label: $l,
      ProgramArguments: ["/usr/local/libexec/rh7-fleet-launcher", "audit"],
      StartCalendarInterval: {Hour: 8, Minute: 17}, RunAtLoad: false}]')
    [[ $(q '[.agents[] | select(.name == "fleet-audit")]') == "$(jq -cS . <<<"$want")" ]] \
      || bad "$h: home-manager audit agent is $(q .agents), want $want"
    [[ $(q .retire) == null && $(q .preserve) == null ]] \
      || bad "$h: not a system-daemon host but changes the audit agent"
    echo "$h: home-manager LaunchAgent $LABEL at 08:17 (unchanged)"
  fi
done

[[ $fail -eq 0 ]] || exit 1
echo "fleet audit scheduler: OK"
