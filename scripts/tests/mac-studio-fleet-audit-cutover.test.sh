#!/usr/bin/env bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT="$REPO/scripts/mac-studio-fleet-audit-cutover.sh"
T=$(mktemp -d /tmp/studio-audit-cutover.XXXXXX)
trap 'rm -rf "$T"' EXIT
PYTHON3=$(command -v python3)
REAL_INSTALL=$(command -v install)
export PYTHON3 REAL_INSTALL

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
file_mode() {
  "$PYTHON3" - "$1" <<'PY'
import os
import stat
import sys

print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):o}")
PY
}
fails() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then bad "$name"; else good "$name"; fi
}

mkdir -p "$T/root/bin" "$T/home/Library/LaunchAgents" "$T/root/Library/LaunchDaemons" "$T/state"

cat >"$T/root/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$T/root/bin/sleep"

cat >"$T/root/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$RH7_LAUNCHCTL_LOG"
command=${1:-}
target=${2:-}
source=${3:-}
key=${target//\//_}
job="$RH7_LAUNCHCTL_STATE/$key"
pending="$RH7_LAUNCHCTL_STATE/pending_$key"
case "$command" in
  print)
    if [[ -f "$pending" ]]; then
      count=$(<"$pending")
      if [[ $count -le 1 ]]; then
        rm -f "$pending" "$job"
        exit 1
      fi
      printf '%s\n' "$((count - 1))" >"$pending"
    fi
    [[ -f "$job" ]]
    ;;
  bootout)
    if [[ ${RH7_BOOTOUT_STUCK_TARGET:-} == "$target" ]]; then
      exit 1
    fi
    if [[ ${RH7_BOOTOUT_DELAY_POLLS:-0} -gt 0 ]]; then
      printf '%s\n' "$RH7_BOOTOUT_DELAY_POLLS" >"$pending"
    else
      rm -f "$job"
    fi
    ;;
  bootstrap)
    if [[ $target == system ]]; then
      target=system/com.rh7.collector-runner
    else
      [[ -f "$RH7_LAUNCHCTL_STATE/${target//\//_}" ]] || exit 125
      target="$target/com.rh7.collector-runner"
    fi
    if [[ ${RH7_BOOTSTRAP_FAIL_TARGET:-} == "$target" ]]; then
      if [[ ${RH7_BOOTSTRAP_FAIL_ONCE:-0} != 1 || ! -f "$RH7_LAUNCHCTL_STATE/failed_once_${target//\//_}" ]]; then
        touch "$RH7_LAUNCHCTL_STATE/failed_once_${target//\//_}"
        exit 36
      fi
    fi
    job="$RH7_LAUNCHCTL_STATE/${target//\//_}"
    [[ ! -f "$job" ]] || exit 37
    cp "$source" "$job"
    ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$T/root/bin/launchctl"

cat >"$T/root/bin/install" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
count=${#args[@]}
source=${args[$((count - 2))]}
target=${args[$((count - 1))]}
if [[ ${RH7_INSTALL_FAIL_RESTORE_TARGET:-} == "$target" ]]; then
  case "$source" in
    "${TMPDIR:-/tmp}"/rh7-fleet-audit-daemon.*) exit 48 ;;
  esac
fi
"$REAL_INSTALL" "$@"
if [[ ${RH7_INSTALL_CORRUPT_SOURCE:-} == "$source" && ${RH7_INSTALL_CORRUPT_TARGET:-} == "$target" ]]; then
  "$PYTHON3" - "$target" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)
plist["RunAtLoad"] = True
with open(sys.argv[1], "wb") as handle:
    plistlib.dump(plist, handle)
PY
fi
STUB
chmod +x "$T/root/bin/install"

export RH7_CUTOVER_TESTING=1 RH7_CUTOVER_TEST_ROOT="$T/root"
export RH7_CUTOVER_TEST_HOME="$T/home" RH7_CUTOVER_TEST_UID=501
RH7_CUTOVER_TEST_USER=$(id -un)
RH7_CUTOVER_TEST_GROUP=$(id -gn)
export RH7_CUTOVER_TEST_USER RH7_CUTOVER_TEST_GROUP
export RH7_LAUNCHCTL_STATE="$T/state" RH7_LAUNCHCTL_LOG="$T/launchctl.log"
export CHOWN INSTALL="$T/root/bin/install"
CHOWN=$(command -v chown)

agent="$T/home/Library/LaunchAgents/com.rh7.collector-runner.plist"
backup="$agent.pre-daemon.bak"
daemon="$T/root/Library/LaunchDaemons/com.rh7.collector-runner.plist"
gui_domain="$RH7_LAUNCHCTL_STATE/gui_501"
gui_job="$RH7_LAUNCHCTL_STATE/gui_501_com.rh7.collector-runner"
system_job="$RH7_LAUNCHCTL_STATE/system_com.rh7.collector-runner"
daemon_source="$T/daemon-source.plist"
replacement_source="$T/daemon-replacement.plist"

cat >"$daemon_source" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.rh7.collector-runner</string>
<key>ProgramArguments</key><array><string>/usr/local/libexec/rh7-fleet-launcher</string><string>audit</string></array>
<key>UserName</key><string>rouvenheck</string>
<key>GroupName</key><string>staff</string>
<key>StartCalendarInterval</key><array><dict><key>Hour</key><integer>8</integer><key>Minute</key><integer>17</integer></dict></array>
<key>RunAtLoad</key><false/>
<key>EnvironmentVariables</key><dict>
<key>HOME</key><string>/Users/rouvenheck</string>
<key>USER</key><string>rouvenheck</string>
<key>LOGNAME</key><string>rouvenheck</string>
<key>PATH</key><string>/etc/profiles/per-user/rouvenheck/bin:/usr/bin:/bin</string>
</dict>
<key>WorkingDirectory</key><string>/Users/rouvenheck</string>
<key>StandardOutPath</key><string>/Users/rouvenheck/Library/Logs/com.rh7.collector-runner.out.log</string>
<key>StandardErrorPath</key><string>/Users/rouvenheck/Library/Logs/com.rh7.collector-runner.err.log</string>
</dict></plist>
PLIST

"$PYTHON3" - "$daemon_source" "$replacement_source" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)
plist["ReplacementGeneration"] = "new"
with open(sys.argv[2], "wb") as handle:
    plistlib.dump(plist, handle)
PY

make_agent() {
  local path=$1 marker=$2
  cat >"$path" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.rh7.collector-runner</string>
<key>ProgramArguments</key><array><string>/bin/echo</string><string>$marker</string></array>
<key>StartCalendarInterval</key><dict><key>Hour</key><integer>8</integer><key>Minute</key><integer>17</integer></dict>
<key>RunAtLoad</key><false/>
</dict></plist>
PLIST
  chown "$RH7_CUTOVER_TEST_USER:$RH7_CUTOVER_TEST_GROUP" "$path"
}

reset_case() {
  rm -rf "$T/state" "$T/home/Library/LaunchAgents" "$T/home/Library/Logs" "$T/root/Library/LaunchDaemons"
  mkdir -p "$T/state" "$T/home/Library/LaunchAgents" "$T/root/Library/LaunchDaemons"
  : >"$RH7_LAUNCHCTL_LOG"
  touch "$gui_domain"
  unset RH7_BOOTOUT_STUCK_TARGET RH7_BOOTOUT_DELAY_POLLS RH7_BOOTSTRAP_FAIL_TARGET RH7_BOOTSTRAP_FAIL_ONCE
  unset RH7_INSTALL_CORRUPT_SOURCE RH7_INSTALL_CORRUPT_TARGET RH7_INSTALL_FAIL_RESTORE_TARGET
}

stage_daemon() {
  cp "$daemon_source" "$daemon"
  chown "$RH7_CUTOVER_TEST_USER:$RH7_CUTOVER_TEST_GROUP" "$daemon"
  chmod "${1:-0444}" "$daemon"
  cp "$daemon" "$system_job"
}

# A bad replacement must not disturb the working GUI job or create a backup.
reset_case
make_agent "$agent" working
touch "$gui_job"
printf 'not a plist\n' >"$daemon"
touch "$system_job"
fails "cutover rejects an invalid daemon before touching the agent" bash "$SCRIPT" cutover
check "invalid cutover keeps the live agent" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
check "invalid cutover keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded
check "invalid cutover creates no backup" "$([[ -e "$backup" ]] && echo yes || echo no)" no

# Home Manager's pre-cleanup preservation proves the new system job, makes a
# private rollback copy, and never stops the still-working agent.
reset_case
make_agent "$agent" activation-preserve
stage_daemon 0444
touch "$gui_job"
bash "$SCRIPT" preserve >/dev/null
check "activation preserve creates a private backup" "$(file_mode "$backup")" 600
check "activation preserve keeps the live agent" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
check "activation preserve keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded

reset_case
make_agent "$agent" preserve-no-domain
stage_daemon 0444
touch "$gui_job"
rm -f "$gui_domain"
fails "activation preserve refuses without a gui domain" bash "$SCRIPT" preserve
check "failed activation preserve creates no backup" "$([[ -e "$backup" ]] && echo yes || echo no)" no

# The root post-activation step converts nix-darwin's healthy 0444 copy into
# the required root-owned 0644 file without touching either scheduler job.
reset_case
make_agent "$agent" normalize-agent
stage_daemon 0444
touch "$gui_job"
bash "$SCRIPT" normalize >/dev/null
check "post-activation normalize sets daemon mode 0644" "$(file_mode "$daemon")" 644
check "post-activation normalize keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded

# The declarative 0444 copy is normalized, then the verified daemon replaces
# the old agent and the secret-bearing backup is private.
reset_case
make_agent "$agent" secret-one
stage_daemon 0444
touch "$gui_job"
bash "$SCRIPT" cutover >/dev/null
check "cutover removes the live agent" "$([[ -e "$agent" ]] && echo yes || echo no)" no
check "cutover stops the gui job" "$([[ -e "$gui_job" ]] && echo loaded || echo gone)" gone
check "cutover keeps the system job" "$([[ -e "$system_job" ]] && echo loaded || echo gone)" loaded
check "backup is mode 0600" "$(file_mode "$backup")" 600
check "declarative daemon is normalized to 0644" "$(file_mode "$daemon")" 644

# A stale rollback copy fails closed until the owner explicitly replaces it.
reset_case
make_agent "$agent" current-secret
make_agent "$backup" stale-secret
chmod 0600 "$backup"
stage_daemon 0444
touch "$gui_job"
fails "cutover rejects a differing backup without consent" bash "$SCRIPT" cutover
check "stale-backup failure keeps the agent" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
check "stale-backup failure keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded
bash "$SCRIPT" cutover --replace-backup >/dev/null
check "replacement backup contains current value" "$(grep -c current-secret "$backup")" 1

# A stuck GUI bootout retains its live plist; an identical leftover backup does
# not block a safe retry.
reset_case
make_agent "$agent" retry-secret
stage_daemon 0444
touch "$gui_job"
export RH7_BOOTOUT_STUCK_TARGET=gui/501/com.rh7.collector-runner
fails "cutover fails when gui bootout never completes" bash "$SCRIPT" cutover
check "failed cutover keeps the live plist" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
unset RH7_BOOTOUT_STUCK_TARGET
bash "$SCRIPT" cutover >/dev/null
check "retry accepts its identical private backup" "$(file_mode "$backup")" 600

# Manual install failures leave the working agent loaded, and retry succeeds.
reset_case
make_agent "$agent" install-retry
touch "$gui_job"
export RH7_BOOTSTRAP_FAIL_TARGET=system/com.rh7.collector-runner
fails "install surfaces bootstrap failure" bash "$SCRIPT" install "$daemon_source"
check "bootstrap failure keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded
check "bootstrap failure keeps the live agent" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
unset RH7_BOOTSTRAP_FAIL_TARGET
bash "$SCRIPT" install "$daemon_source" >/dev/null
check "install retry loads the system job" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "install retry retires the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" gone

# A post-cutover replacement failure restores and reloads the previous daemon;
# it never leaves both scheduler domains unloaded.
reset_case
make_agent "$backup" post-cutover-backup
chmod 0600 "$backup"
stage_daemon 0644
cp "$daemon" "$T/daemon-before-install"
export RH7_BOOTSTRAP_FAIL_TARGET=system/com.rh7.collector-runner RH7_BOOTSTRAP_FAIL_ONCE=1
fails "post-cutover install surfaces replacement failure" bash "$SCRIPT" install "$replacement_source"
check "failed post-cutover install reloads the system job" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "failed post-cutover install restores daemon file" "$(cmp -s "$daemon" "$T/daemon-before-install" && echo same || echo changed)" same
check "failed post-cutover install restores loaded config" "$(cmp -s "$system_job" "$T/daemon-before-install" && echo same || echo changed)" same
check "failed post-cutover install does not invent a live agent" "$([[ -e "$agent" ]] && echo yes || echo no)" no

# Validation failures after bootstrap must enter recovery before the working
# GUI scheduler is retired. This exercises function calls made under `!`.
reset_case
make_agent "$agent" semantic-verification-guard
touch "$gui_job"
stage_daemon 0644
cp "$daemon" "$T/daemon-before-semantic-failure"
export RH7_INSTALL_CORRUPT_SOURCE="$replacement_source" RH7_INSTALL_CORRUPT_TARGET="$daemon"
fails "install surfaces post-bootstrap semantic validation failure" bash "$SCRIPT" install "$replacement_source"
check "semantic failure keeps the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded
check "semantic failure keeps the live agent" "$([[ -f "$agent" ]] && echo yes || echo no)" yes
check "semantic failure restores daemon file" "$(cmp -s "$daemon" "$T/daemon-before-semantic-failure" && echo same || echo changed)" same
check "semantic failure restores loaded config" "$(cmp -s "$system_job" "$T/daemon-before-semantic-failure" && echo same || echo changed)" same

# If the prior daemon snapshot cannot be copied back, recovery must stop and
# must not bootstrap the still-installed replacement as though it were prior.
reset_case
make_agent "$backup" restore-copy-failure
chmod 0600 "$backup"
stage_daemon 0644
export RH7_BOOTSTRAP_FAIL_TARGET=system/com.rh7.collector-runner RH7_BOOTSTRAP_FAIL_ONCE=1
export RH7_INSTALL_FAIL_RESTORE_TARGET="$daemon"
fails "install surfaces prior-daemon restore copy failure" bash "$SCRIPT" install "$replacement_source"
check "restore copy failure leaves replacement unloaded" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" gone
check "restore copy failure does not bootstrap unrestored plist" "$(grep -c '^bootstrap system ' "$RH7_LAUNCHCTL_LOG" || true)" 1

# Slow system bootout is bounded and completes before the replacement bootstrap.
reset_case
make_agent "$agent" slow-install
stage_daemon 0644
touch "$gui_job"
export RH7_BOOTOUT_DELAY_POLLS=3
bash "$SCRIPT" install "$daemon_source" >/dev/null
check "install waits through slow system bootout" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded

# A missing GUI domain is an absolute no-change gate for install.
reset_case
make_agent "$agent" no-domain
stage_daemon 0644
touch "$gui_job"
cp "$daemon" "$T/daemon-before"
rm -f "$gui_domain"
fails "install refuses without a gui domain" bash "$SCRIPT" install "$daemon_source"
check "missing-domain install leaves daemon content" "$(cmp -s "$daemon" "$T/daemon-before" && echo same || echo changed)" same
check "missing-domain install leaves system loaded" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "missing-domain install creates no backup" "$([[ -e "$backup" ]] && echo yes || echo no)" no

# Rollback preflights domain, parse, and metadata before stopping the daemon.
reset_case
stage_daemon 0644
printf 'broken\n' >"$backup"
chmod 0600 "$backup"
fails "rollback rejects a malformed backup" bash "$SCRIPT" rollback
check "malformed-backup rollback leaves daemon loaded" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "malformed-backup rollback leaves daemon file" "$([[ -f "$daemon" ]] && echo yes || echo no)" yes

reset_case
make_agent "$backup" good-backup
chmod 0600 "$backup"
stage_daemon 0644
rm -f "$gui_domain"
fails "rollback refuses without a gui domain" bash "$SCRIPT" rollback
check "missing-domain rollback leaves daemon loaded" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "missing-domain rollback creates no live agent" "$([[ -e "$agent" ]] && echo yes || echo no)" no

# An old generation may already have restored and loaded the label. Rollback
# must reload it from the exact preserved file rather than retaining stale
# launchd configuration in memory.
reset_case
make_agent "$backup" preserved-agent
chmod 0600 "$backup"
make_agent "$agent" generated-agent
stage_daemon 0644
cp "$agent" "$gui_job"
bash "$SCRIPT" rollback >/dev/null
check "already-loaded rollback removes daemon" "$([[ -e "$daemon" ]] && echo yes || echo no)" no
check "already-loaded rollback restores preserved file" "$(cmp -s "$agent" "$backup" && echo same || echo changed)" same
check "already-loaded rollback reloads once" "$(grep -c '^bootstrap gui/501 ' "$RH7_LAUNCHCTL_LOG" || true)" 1
check "already-loaded rollback refreshes loaded config" "$(cmp -s "$gui_job" "$backup" && echo same || echo stale)" same
check "restored agent is mode 0600" "$(file_mode "$agent")" 600

# If GUI bootstrap fails, rollback leaves the system daemon in place.
reset_case
make_agent "$backup" bootstrap-failure
chmod 0600 "$backup"
stage_daemon 0644
export RH7_BOOTSTRAP_FAIL_TARGET=gui/501/com.rh7.collector-runner
fails "rollback surfaces gui bootstrap failure" bash "$SCRIPT" rollback
check "gui bootstrap failure keeps daemon loaded" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" loaded
check "gui bootstrap failure keeps daemon file" "$([[ -f "$daemon" ]] && echo yes || echo no)" yes

# A normal rollback loads the RunAtLoad=false agent first, tolerates a slow
# daemon bootout, and only then removes the daemon file.
reset_case
make_agent "$backup" rollback-success
chmod 0600 "$backup"
stage_daemon 0644
export RH7_BOOTOUT_DELAY_POLLS=3
bash "$SCRIPT" rollback >/dev/null
check "rollback loads the gui job" "$([[ -f "$gui_job" ]] && echo loaded || echo gone)" loaded
check "rollback waits for system job to stop" "$([[ -f "$system_job" ]] && echo loaded || echo gone)" gone
check "rollback removes daemon after stop" "$([[ -e "$daemon" ]] && echo yes || echo no)" no

# Verify checks semantic fields and real metadata, not only launchctl state.
reset_case
stage_daemon 0644
bash "$SCRIPT" verify >/dev/null
good "verify accepts the complete daemon contract"
chmod 0444 "$daemon"
fails "verify rejects wrong daemon mode" bash "$SCRIPT" verify
chmod 0644 "$daemon"
"$PYTHON3" - "$daemon" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)
plist["RunAtLoad"] = True
with open(sys.argv[1], "wb") as handle:
    plistlib.dump(plist, handle)
PY
fails "verify rejects a side-effecting RunAtLoad daemon" bash "$SCRIPT" verify

echo "passed: $pass  failed: $fail"
[[ $fail -eq 0 ]]
