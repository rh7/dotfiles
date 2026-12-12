#!/usr/bin/env bash
# Owner-window helper for rouvens-mac-studio's collector-runner migration.
# The declarative switch installs the daemon while leaving the working agent
# alone. Run `cutover` only after that switch completes successfully.
set -euo pipefail

LABEL=com.rh7.collector-runner
AUDIT_USER=rouvenheck
AUDIT_GROUP=staff
AUDIT_HOME=/Users/rouvenheck
AUDIT_UID=501
DAEMON_USER=root
DAEMON_GROUP=wheel
AGENT="$AUDIT_HOME/Library/LaunchAgents/$LABEL.plist"
AGENT_BACKUP="$AGENT.pre-daemon.bak"
DAEMON="/Library/LaunchDaemons/$LABEL.plist"
LOG_DIR="$AUDIT_HOME/Library/Logs"

# Test-only path and identity seams. Production defaults to the absolute system
# binaries and real Studio paths; command variables remain injectable for tests.
if [[ "${RH7_CUTOVER_TESTING:-}" == 1 ]]; then
  TEST_ROOT=${RH7_CUTOVER_TEST_ROOT:?RH7_CUTOVER_TEST_ROOT is required in tests}
  AUDIT_HOME=${RH7_CUTOVER_TEST_HOME:?RH7_CUTOVER_TEST_HOME is required in tests}
  AUDIT_UID=${RH7_CUTOVER_TEST_UID:-501}
  AUDIT_USER=${RH7_CUTOVER_TEST_USER:?RH7_CUTOVER_TEST_USER is required in tests}
  AUDIT_GROUP=${RH7_CUTOVER_TEST_GROUP:?RH7_CUTOVER_TEST_GROUP is required in tests}
  DAEMON_USER=$AUDIT_USER
  DAEMON_GROUP=$AUDIT_GROUP
  AGENT="$AUDIT_HOME/Library/LaunchAgents/$LABEL.plist"
  AGENT_BACKUP="$AGENT.pre-daemon.bak"
  DAEMON="$TEST_ROOT/Library/LaunchDaemons/$LABEL.plist"
  LOG_DIR="$AUDIT_HOME/Library/Logs"
  LAUNCHCTL=${LAUNCHCTL:-$TEST_ROOT/bin/launchctl}
  SLEEP=${SLEEP:-$TEST_ROOT/bin/sleep}
else
  LAUNCHCTL=${LAUNCHCTL:-/bin/launchctl}
  SLEEP=${SLEEP:-/bin/sleep}
fi

INSTALL=${INSTALL:-/usr/bin/install}
CHOWN=${CHOWN:-/usr/sbin/chown}
CHMOD=${CHMOD:-/bin/chmod}
CMP=${CMP:-/usr/bin/cmp}
RM=${RM:-/bin/rm}
MKTEMP=${MKTEMP:-/usr/bin/mktemp}
PLUTIL=${PLUTIL:-$(command -v plutil 2>/dev/null || true)}
PYTHON3=${PYTHON3:-/usr/bin/python3}

usage() {
  echo "usage: $0 preserve | normalize | cutover [--replace-backup] | verify | install <generated-daemon.plist> [--replace-backup] | rollback" >&2
  exit 2
}

need_root() {
  [[ "${RH7_CUTOVER_TESTING:-}" == 1 || $EUID -eq 0 ]] || {
    echo "error: $1 requires root (run with sudo)" >&2
    exit 1
  }
}

wait_gone() {
  local target=$1 waited=0
  while "$LAUNCHCTL" print "$target" >/dev/null 2>&1; do
    if [[ $waited -ge 30 ]]; then
      echo "error: $target is still loaded after 30 seconds" >&2
      return 1
    fi
    "$SLEEP" 1
    waited=$((waited + 1))
  done
}

require_gui_domain() {
  if ! "$LAUNCHCTL" print "gui/$AUDIT_UID" >/dev/null 2>&1; then
    echo "error: gui/$AUDIT_UID does not exist; log in as $AUDIT_USER and retry (nothing was changed)" >&2
    return 1
  fi
}

strict_parse() {
  local plist=$1
  "$PYTHON3" - "$plist" <<'PY' || return 1
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    value = plistlib.load(handle)
assert isinstance(value, dict), "plist root must be a dictionary"
PY
  if [[ -n "$PLUTIL" && -x "$PLUTIL" ]]; then
    "$PLUTIL" -lint "$plist" >/dev/null || return 1
  fi
}

validate_agent_backup() {
  local plist=$1
  strict_parse "$plist" || return 1
  "$PYTHON3" - "$plist" <<'PY' || return 1
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)
assert plist["Label"] == "com.rh7.collector-runner"
assert plist.get("RunAtLoad") is False
PY
}

validate_daemon_plist() {
  local plist=$1
  strict_parse "$plist" || return 1
  "$PYTHON3" - "$plist" <<'PY' || return 1
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)

assert plist["Label"] == "com.rh7.collector-runner"
assert plist["ProgramArguments"] == [
    "/usr/local/libexec/rh7-fleet-launcher",
    "audit",
]
assert plist["UserName"] == "rouvenheck"
assert plist["GroupName"] == "staff"
assert plist["StartCalendarInterval"] == [{"Hour": 8, "Minute": 17}]
assert plist["RunAtLoad"] is False
assert "KeepAlive" not in plist
environment = plist["EnvironmentVariables"]
assert environment["HOME"] == "/Users/rouvenheck"
assert environment["USER"] == "rouvenheck"
assert environment["LOGNAME"] == "rouvenheck"
assert "/etc/profiles/per-user/rouvenheck/bin" in environment["PATH"].split(":")
assert plist["WorkingDirectory"] == "/Users/rouvenheck"
assert plist["StandardOutPath"] == "/Users/rouvenheck/Library/Logs/com.rh7.collector-runner.out.log"
assert plist["StandardErrorPath"] == "/Users/rouvenheck/Library/Logs/com.rh7.collector-runner.err.log"
PY
}

require_metadata() {
  local path=$1 expected=$2 description=$3 actual
  actual=$("$PYTHON3" - "$path" <<'PY'
import grp
import os
import pwd
import stat
import sys

value = os.stat(sys.argv[1])
print(f"{pwd.getpwuid(value.st_uid).pw_name}:{grp.getgrgid(value.st_gid).gr_name}:{stat.S_IMODE(value.st_mode):o}")
PY
  )
  [[ $actual == "$expected" ]] || {
    echo "error: $description must be $expected (found $actual): $path" >&2
    return 1
  }
}

prepare_backup() {
  local replace_backup=$1

  if [[ -e "$AGENT" || -L "$AGENT" ]]; then
    validate_agent_backup "$AGENT"
    if [[ -e "$AGENT_BACKUP" || -L "$AGENT_BACKUP" ]]; then
      [[ ! -L "$AGENT_BACKUP" ]] || {
        echo "error: refusing symlink rollback copy: $AGENT_BACKUP" >&2
        return 1
      }
      validate_agent_backup "$AGENT_BACKUP"
      if ! "$CMP" -s "$AGENT" "$AGENT_BACKUP"; then
        if [[ $replace_backup != 1 ]]; then
          echo "error: $AGENT_BACKUP differs from the live agent; inspect both, then retry with --replace-backup to preserve the live plist" >&2
          return 1
        fi
        secure_backup_copy
        echo "replaced stale rollback copy with the current live agent" >&2
      fi
    else
      secure_backup_copy
      echo "backed up $AGENT to $AGENT_BACKUP" >&2
    fi
    if [[ $EUID -eq 0 || ${RH7_CUTOVER_TESTING:-} == 1 ]]; then
      "$CHOWN" "$AUDIT_USER:$AUDIT_GROUP" "$AGENT_BACKUP"
    fi
    "$CHMOD" 0600 "$AGENT_BACKUP"
  else
    [[ -f "$AGENT_BACKUP" ]] || {
      echo "error: neither live agent nor rollback copy exists: $AGENT" >&2
      return 1
    }
    [[ ! -L "$AGENT_BACKUP" ]] || {
      echo "error: refusing symlink rollback copy: $AGENT_BACKUP" >&2
      return 1
    }
    validate_agent_backup "$AGENT_BACKUP"
  fi

  validate_agent_backup "$AGENT_BACKUP"
  require_metadata "$AGENT_BACKUP" "$AUDIT_USER:$AUDIT_GROUP:600" "rollback copy"
}

secure_backup_copy() {
  if [[ $EUID -eq 0 || ${RH7_CUTOVER_TESTING:-} == 1 ]]; then
    "$INSTALL" -m 0600 -o "$AUDIT_USER" -g "$AUDIT_GROUP" "$AGENT" "$AGENT_BACKUP"
  else
    (umask 077; "$INSTALL" -m 0600 "$AGENT" "$AGENT_BACKUP")
  fi
}

normalize_daemon_metadata() {
  "$CHOWN" "$DAEMON_USER:$DAEMON_GROUP" "$DAEMON"
  "$CHMOD" 0644 "$DAEMON"
}

verify_daemon_loaded() {
  validate_daemon_plist "$DAEMON" || return 1
  require_metadata "$DAEMON" "$DAEMON_USER:$DAEMON_GROUP:644" "daemon plist" || return 1
  "$LAUNCHCTL" print "system/$LABEL" >/dev/null || return 1
}

verify() {
  verify_daemon_loaded
  if "$LAUNCHCTL" print "gui/$AUDIT_UID/$LABEL" >/dev/null 2>&1; then
    echo "error: gui/$AUDIT_UID/$LABEL is still loaded" >&2
    return 1
  fi
  [[ ! -e "$AGENT" && ! -L "$AGENT" ]] || {
    echo "error: old LaunchAgent still exists at $AGENT" >&2
    return 1
  }
  echo "$LABEL is loaded only in the system domain"
}

preserve() {
  # Home Manager runs this after nix-darwin has loaded the replacement but
  # before it can clean up a matching previous-generation agent. A divergent
  # imperative agent is left for the owner-window `cutover` command.
  validate_daemon_plist "$DAEMON"
  "$LAUNCHCTL" print "system/$LABEL" >/dev/null
  if [[ -e "$AGENT" || -L "$AGENT" ]]; then
    require_gui_domain
    prepare_backup 0
  fi
}

normalize() {
  need_root normalize
  validate_daemon_plist "$DAEMON"
  "$LAUNCHCTL" print "system/$LABEL" >/dev/null
  normalize_daemon_metadata
  verify_daemon_loaded
}

retire_agent() {
  local target="gui/$AUDIT_UID/$LABEL"
  if "$LAUNCHCTL" print "$target" >/dev/null 2>&1; then
    if ! "$LAUNCHCTL" bootout "$target" >/dev/null 2>&1; then
      echo "warning: launchctl bootout returned an error; checking whether $target stopped" >&2
    fi
    wait_gone "$target" || {
      echo "error: keeping the live agent at $AGENT; the verified system daemon remains loaded" >&2
      return 1
    }
  fi
  "$RM" -f "$AGENT"
}

restore_previous_daemon() {
  local previous_daemon=$1 system_was_loaded=$2 target="system/$LABEL"

  if "$LAUNCHCTL" print "$target" >/dev/null 2>&1; then
    if ! "$LAUNCHCTL" bootout "$target" >/dev/null 2>&1; then
      echo "warning: launchctl bootout returned an error while recovering $target" >&2
    fi
    wait_gone "$target" || return 1
  fi

  if [[ $system_was_loaded == 1 ]]; then
    "$INSTALL" -m 0644 -o "$DAEMON_USER" -g "$DAEMON_GROUP" "$previous_daemon" "$DAEMON" || return 1
    "$LAUNCHCTL" bootstrap system "$DAEMON" || return 1
    verify_daemon_loaded || return 1
  else
    "$RM" -f "$DAEMON" || return 1
  fi
}

cutover() {
  need_root cutover
  local replace_backup=${1:-0}

  # Every read-only preflight precedes metadata normalization, backup creation,
  # or stopping the old job. In particular, a missing GUI login changes nothing.
  validate_daemon_plist "$DAEMON"
  require_gui_domain
  "$LAUNCHCTL" print "system/$LABEL" >/dev/null

  prepare_backup "$replace_backup"
  normalize_daemon_metadata
  verify_daemon_loaded
  "$INSTALL" -d -m 0755 -o "$AUDIT_USER" -g "$AUDIT_GROUP" "$LOG_DIR"
  retire_agent
  verify
}

install_daemon() {
  need_root install
  local source=$1 replace_backup=${2:-0} previous_daemon="" system_was_loaded=0

  # Keep the working GUI job loaded until the replacement daemon is installed,
  # bootstrapped, and fully verified. A failed retry accepts an identical backup.
  validate_daemon_plist "$source"
  require_gui_domain
  prepare_backup "$replace_backup"

  if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
    verify_daemon_loaded
    [[ -f "$DAEMON" ]] || {
      echo "error: system/$LABEL is loaded but its plist is missing: $DAEMON" >&2
      return 1
    }
    previous_daemon=$("$MKTEMP" "${TMPDIR:-/tmp}/rh7-fleet-audit-daemon.XXXXXX")
    if ! "$INSTALL" -m 0600 "$DAEMON" "$previous_daemon"; then
      "$RM" -f "$previous_daemon"
      return 1
    fi
    system_was_loaded=1
    if ! "$LAUNCHCTL" bootout "system/$LABEL" >/dev/null 2>&1; then
      echo "warning: launchctl bootout returned an error; checking whether system/$LABEL stopped" >&2
    fi
    if ! wait_gone "system/$LABEL"; then
      "$RM" -f "$previous_daemon"
      return 1
    fi
  fi
  if ! "$INSTALL" -d -m 0755 -o "$DAEMON_USER" -g "$DAEMON_GROUP" "$(dirname "$DAEMON")" \
    || ! "$INSTALL" -m 0644 -o "$DAEMON_USER" -g "$DAEMON_GROUP" "$source" "$DAEMON" \
    || ! "$LAUNCHCTL" bootstrap system "$DAEMON" \
    || ! verify_daemon_loaded \
    || ! "$INSTALL" -d -m 0755 -o "$AUDIT_USER" -g "$AUDIT_GROUP" "$LOG_DIR"; then
    echo "warning: replacement daemon failed; restoring the previous scheduler state" >&2
    if ! restore_previous_daemon "$previous_daemon" "$system_was_loaded"; then
      "$RM" -f "$previous_daemon"
      echo "error: replacement and automatic recovery both failed" >&2
      return 1
    fi
    "$RM" -f "$previous_daemon"
    return 1
  fi
  "$RM" -f "$previous_daemon"
  retire_agent
  verify
}

rollback() {
  need_root rollback

  # All rollback prerequisites are read and validated before the daemon is
  # stopped or removed. Without a GUI domain there is nowhere safe to restore.
  require_gui_domain
  [[ -f "$AGENT_BACKUP" ]] || {
    echo "error: rollback copy is missing: $AGENT_BACKUP" >&2
    return 1
  }
  [[ ! -L "$AGENT_BACKUP" ]] || {
    echo "error: refusing symlink rollback copy: $AGENT_BACKUP" >&2
    return 1
  }
  validate_agent_backup "$AGENT_BACKUP"
  require_metadata "$AGENT_BACKUP" "$AUDIT_USER:$AUDIT_GROUP:600" "rollback copy"

  local gui_target="gui/$AUDIT_UID/$LABEL"

  # Put the exact preserved file back first, then reload the label so launchd
  # cannot retain an already-loaded old generation in memory. Prove the
  # replacement can load before withdrawing the system daemon.
  "$INSTALL" -d -m 0755 -o "$AUDIT_USER" -g "$AUDIT_GROUP" "$(dirname "$AGENT")"
  "$INSTALL" -m 0600 -o "$AUDIT_USER" -g "$AUDIT_GROUP" "$AGENT_BACKUP" "$AGENT"
  validate_agent_backup "$AGENT"
  require_metadata "$AGENT" "$AUDIT_USER:$AUDIT_GROUP:600" "restored agent"
  if "$LAUNCHCTL" print "$gui_target" >/dev/null 2>&1; then
    if ! "$LAUNCHCTL" bootout "$gui_target" >/dev/null 2>&1; then
      echo "warning: launchctl bootout returned an error while reloading $gui_target" >&2
    fi
    wait_gone "$gui_target"
  fi
  "$LAUNCHCTL" bootstrap "gui/$AUDIT_UID" "$AGENT"
  "$LAUNCHCTL" print "$gui_target" >/dev/null

  if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
    if ! "$LAUNCHCTL" bootout "system/$LABEL" >/dev/null 2>&1; then
      echo "warning: launchctl bootout returned an error; checking whether system/$LABEL stopped" >&2
    fi
    wait_gone "system/$LABEL"
  fi
  "$RM" -f "$DAEMON"
  "$LAUNCHCTL" print "$gui_target" >/dev/null
  echo "restored $AGENT from $AGENT_BACKUP"
}

case "${1:-}" in
  preserve) [[ $# -eq 1 ]] || usage; preserve ;;
  normalize) [[ $# -eq 1 ]] || usage; normalize ;;
  cutover)
    [[ $# -le 2 ]] || usage
    [[ $# -eq 1 || ${2:-} == --replace-backup ]] || usage
    cutover "$([[ ${2:-} == --replace-backup ]] && echo 1 || echo 0)"
    ;;
  verify) [[ $# -eq 1 ]] || usage; verify ;;
  install)
    [[ $# -ge 2 && $# -le 3 ]] || usage
    [[ $# -eq 2 || ${3:-} == --replace-backup ]] || usage
    install_daemon "$2" "$([[ ${3:-} == --replace-backup ]] && echo 1 || echo 0)"
    ;;
  rollback) [[ $# -eq 1 ]] || usage; rollback ;;
  *) usage ;;
esac
