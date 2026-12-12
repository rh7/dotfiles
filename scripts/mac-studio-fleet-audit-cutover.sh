#!/usr/bin/env bash
# Owner-window helper for rouvens-mac-studio's collector-runner migration.
# nix-darwin normally installs/bootstraps the daemon; its activation calls the
# `prepare` mode so the previous agent is preserved and retired first.
set -euo pipefail

LABEL=com.rh7.collector-runner
AUDIT_USER=rouvenheck
AUDIT_HOME=/Users/rouvenheck
AUDIT_UID=501
AGENT="$AUDIT_HOME/Library/LaunchAgents/$LABEL.plist"
AGENT_BACKUP="$AGENT.pre-daemon.bak"
DAEMON="/Library/LaunchDaemons/$LABEL.plist"
LOG_DIR="$AUDIT_HOME/Library/Logs"

# Test-only path and filesystem seams. Production always uses absolute system
# binaries and the real Studio paths, including when invoked through sudo.
if [[ "${RH7_CUTOVER_TESTING:-}" == 1 ]]; then
  TEST_ROOT=${RH7_CUTOVER_TEST_ROOT:?RH7_CUTOVER_TEST_ROOT is required in tests}
  AUDIT_HOME=${RH7_CUTOVER_TEST_HOME:?RH7_CUTOVER_TEST_HOME is required in tests}
  AUDIT_UID=${RH7_CUTOVER_TEST_UID:-501}
  AGENT="$AUDIT_HOME/Library/LaunchAgents/$LABEL.plist"
  AGENT_BACKUP="$AGENT.pre-daemon.bak"
  DAEMON="$TEST_ROOT/Library/LaunchDaemons/$LABEL.plist"
  LOG_DIR="$AUDIT_HOME/Library/Logs"
  LAUNCHCTL="$TEST_ROOT/bin/launchctl"
  INSTALL="$TEST_ROOT/bin/install"
  CHOWN="$TEST_ROOT/bin/chown"
  CHMOD="$TEST_ROOT/bin/chmod"
  CP="$TEST_ROOT/bin/cp"
  RM="$TEST_ROOT/bin/rm"
  SLEEP="$TEST_ROOT/bin/sleep"
  PLUTIL="$TEST_ROOT/bin/plutil"
  STAT="$TEST_ROOT/bin/stat"
  PYTHON3="$TEST_ROOT/bin/python3"
else
  LAUNCHCTL=/bin/launchctl
  INSTALL=/usr/bin/install
  CHOWN=/usr/sbin/chown
  CHMOD=/bin/chmod
  CP=/bin/cp
  RM=/bin/rm
  SLEEP=/bin/sleep
  PLUTIL=/usr/bin/plutil
  STAT=/usr/bin/stat
  PYTHON3=/usr/bin/python3
fi

usage() {
  echo "usage: $0 prepare | verify | install <generated-daemon.plist> | rollback" >&2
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

prepare() {
  need_root prepare
  "$INSTALL" -d -m 0755 -o "$AUDIT_USER" -g staff "$LOG_DIR"

  if [[ -e "$AGENT" || -L "$AGENT" ]]; then
    if [[ ! -e "$AGENT_BACKUP" && ! -L "$AGENT_BACKUP" ]]; then
      "$CP" -pL "$AGENT" "$AGENT_BACKUP"
      "$CHOWN" "$AUDIT_USER":staff "$AGENT_BACKUP"
      "$CHMOD" 0644 "$AGENT_BACKUP"
      echo "backed up $AGENT to $AGENT_BACKUP" >&2
    else
      echo "keeping existing collector-runner rollback copy at $AGENT_BACKUP" >&2
    fi
  fi

  local target="gui/$AUDIT_UID/$LABEL"
  if "$LAUNCHCTL" print "$target" >/dev/null 2>&1; then
    "$LAUNCHCTL" bootout "$target" >/dev/null 2>&1 || true
    wait_gone "$target" || {
      echo "error: keeping $AGENT for rollback" >&2
      return 1
    }
  fi
  "$RM" -f "$AGENT"
}

verify() {
  "$PLUTIL" -lint "$DAEMON" >/dev/null
  "$PYTHON3" - "$DAEMON" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    plist = plistlib.load(handle)
assert plist["Label"] == "com.rh7.collector-runner"
assert plist["UserName"] == "rouvenheck"
assert plist["EnvironmentVariables"]["HOME"] == "/Users/rouvenheck"
assert "/etc/profiles/per-user/rouvenheck/bin" in plist["EnvironmentVariables"]["PATH"].split(":")
assert plist["WorkingDirectory"] == "/Users/rouvenheck"
PY
  [[ $("$STAT" -f '%Su:%Sg:%Lp' "$DAEMON") == root:wheel:644 ]] || {
    echo "error: $DAEMON must be root:wheel 0644" >&2
    return 1
  }
  "$LAUNCHCTL" print "system/$LABEL" >/dev/null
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

install_daemon() {
  need_root install
  local source=${1:?generated daemon plist is required}
  "$PLUTIL" -lint "$source" >/dev/null
  prepare
  if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
    "$LAUNCHCTL" bootout "system/$LABEL" >/dev/null 2>&1 || true
    wait_gone "system/$LABEL"
  fi
  "$INSTALL" -d -m 0755 -o root -g wheel "$(dirname "$DAEMON")"
  "$INSTALL" -m 0644 -o root -g wheel "$source" "$DAEMON"
  "$LAUNCHCTL" bootstrap system "$DAEMON"
  verify
}

rollback() {
  need_root rollback
  [[ -f "$AGENT_BACKUP" ]] || {
    echo "error: rollback copy is missing: $AGENT_BACKUP" >&2
    return 1
  }
  if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
    "$LAUNCHCTL" bootout "system/$LABEL" >/dev/null 2>&1 || true
    wait_gone "system/$LABEL"
  fi
  "$RM" -f "$DAEMON"
  "$INSTALL" -d -m 0755 -o "$AUDIT_USER" -g staff "$(dirname "$AGENT")"
  "$INSTALL" -m 0644 -o "$AUDIT_USER" -g staff "$AGENT_BACKUP" "$AGENT"
  "$LAUNCHCTL" bootstrap "gui/$AUDIT_UID" "$AGENT"
  "$LAUNCHCTL" print "gui/$AUDIT_UID/$LABEL" >/dev/null
  echo "restored $AGENT from $AGENT_BACKUP"
}

case "${1:-}" in
  prepare) [[ $# -eq 1 ]] || usage; prepare ;;
  verify) [[ $# -eq 1 ]] || usage; verify ;;
  install) [[ $# -eq 2 ]] || usage; install_daemon "$2" ;;
  rollback) [[ $# -eq 1 ]] || usage; rollback ;;
  *) usage ;;
esac
