#!/usr/bin/env bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT="$REPO/scripts/mac-studio-fleet-audit-cutover.sh"
T=$(mktemp -d /tmp/studio-audit-cutover.XXXXXX)
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
good() { echo "  ok - $1"; pass=$((pass + 1)); }
bad() { echo "  not ok - $1"; fail=$((fail + 1)); }
check() {
  if [[ "$2" == "$3" ]]; then
    good "$1"
  else
    bad "$1 (got '$2', want '$3')"
  fi
}

mkdir -p "$T/root/bin" "$T/home/Library/LaunchAgents" "$T/root/Library/LaunchDaemons"

for command in chown chmod sleep; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$T/root/bin/$command"
  chmod +x "$T/root/bin/$command"
done
printf '#!/usr/bin/env bash\nexec /bin/cp "$@"\n' >"$T/root/bin/cp"
printf '#!/usr/bin/env bash\nexec /bin/rm "$@"\n' >"$T/root/bin/rm"
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/root/bin/plutil"
printf '#!/usr/bin/env bash\nexec /usr/bin/python3 "$@"\n' >"$T/root/bin/python3"
chmod +x "$T/root/bin/"{cp,rm,plutil,python3}

cat >"$T/root/bin/install" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -d ]]; then mkdir -p "${@: -1}"; exit 0; fi
source=${@: -2:1}; target=${@: -1}
mkdir -p "$(dirname "$target")"
cp "$source" "$target"
STUB
chmod +x "$T/root/bin/install"

cat >"$T/root/bin/stat" <<'STUB'
#!/usr/bin/env bash
echo root:wheel:644
STUB
chmod +x "$T/root/bin/stat"

cat >"$T/root/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$RH7_LAUNCHCTL_LOG"
target=${2:-}
case "$1" in
  print)
    [[ -f "$RH7_LAUNCHCTL_STATE/${target//\//_}" ]]
    ;;
  bootout)
    [[ "${RH7_BOOTOUT_STUCK:-}" == 1 ]] || rm -f "$RH7_LAUNCHCTL_STATE/${target//\//_}"
    ;;
  bootstrap)
    if [[ "$2" == system ]]; then target="system/com.rh7.collector-runner"; else target="$2/com.rh7.collector-runner"; fi
    touch "$RH7_LAUNCHCTL_STATE/${target//\//_}"
    ;;
esac
STUB
chmod +x "$T/root/bin/launchctl"

export RH7_CUTOVER_TESTING=1 RH7_CUTOVER_TEST_ROOT="$T/root"
export RH7_CUTOVER_TEST_HOME="$T/home" RH7_CUTOVER_TEST_UID=501
export RH7_LAUNCHCTL_STATE="$T/state" RH7_LAUNCHCTL_LOG="$T/launchctl.log"
mkdir -p "$RH7_LAUNCHCTL_STATE"

agent="$T/home/Library/LaunchAgents/com.rh7.collector-runner.plist"
backup="$agent.pre-daemon.bak"
loaded="$RH7_LAUNCHCTL_STATE/gui_501_com.rh7.collector-runner"

echo injected-value >"$agent"
touch "$loaded"
bash "$SCRIPT" prepare >/dev/null 2>&1
check "prepare removes the live agent" "$([[ -e "$agent" ]] && echo yes || echo no)" no
check "prepare preserves the plist verbatim" "$(cat "$backup")" injected-value
check "prepare waits for gui agent to disappear" "$([[ -e "$loaded" ]] && echo loaded || echo gone)" gone
if grep -q 'bootout gui/501/com.rh7.collector-runner' "$RH7_LAUNCHCTL_LOG"; then
  good "prepare bootouts gui/501"
else
  bad "prepare bootouts gui/501"
fi

echo newer-agent >"$agent"
bash "$SCRIPT" prepare >/dev/null 2>&1
check "prepare never overwrites the rollback copy" "$(cat "$backup")" injected-value

echo stuck-agent >"$agent"
touch "$loaded"
if RH7_BOOTOUT_STUCK=1 bash "$SCRIPT" prepare >/dev/null 2>&1; then
  bad "prepare fails when the gui agent stays loaded"
else
  good "prepare fails when the gui agent stays loaded"
fi
check "failed prepare keeps the live agent" "$(cat "$agent")" stuck-agent
rm -f "$loaded"

daemon_source="$T/daemon.plist"
cat >"$daemon_source" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>com.rh7.collector-runner</string>
<key>UserName</key><string>rouvenheck</string>
<key>EnvironmentVariables</key><dict>
<key>HOME</key><string>/Users/rouvenheck</string>
<key>PATH</key><string>/etc/profiles/per-user/rouvenheck/bin:/usr/bin:/bin</string>
</dict>
<key>WorkingDirectory</key><string>/Users/rouvenheck</string>
</dict></plist>
PLIST
rm -f "$agent"
bash "$SCRIPT" install "$daemon_source" >/dev/null
check "install uses the system domain" "$([[ -e "$RH7_LAUNCHCTL_STATE/system_com.rh7.collector-runner" ]] && echo loaded || echo gone)" loaded

bash "$SCRIPT" rollback >/dev/null
check "rollback removes the daemon" "$([[ -e "$T/root/Library/LaunchDaemons/com.rh7.collector-runner.plist" ]] && echo yes || echo no)" no
check "rollback restores the original agent" "$(cat "$agent")" injected-value
check "rollback bootstraps gui/501" "$([[ -e "$loaded" ]] && echo loaded || echo gone)" loaded

echo "passed: $pass  failed: $fail"
[[ $fail -eq 0 ]]
