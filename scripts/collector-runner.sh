#!/usr/bin/env bash
# Pull-based collector runner — rh7/dotfiles (see rh-device-management#83, Phase 2).
#
# Fetches the CURRENT collector from the config service over Tailscale, verifies
# its checksum AND that the server's read-only scan is clean, then runs it
# (read-only, --run). Installed once per device; thereafter what we collect
# is changed centrally (merge to dotfiles) — no need to touch the device again.
#
# Safety:
#   - Tailscale-only origin (config service on the tailnet).
#   - Verifies sha256 against the manifest before executing — never runs
#     unverified bytes.
#   - Refuses to run if the server's read_only_scan is not clean.
#   - Falls back to the cached last-good collector if the service is
#     unreachable; skips entirely if neither is available.
#   - Touches only its own cache + logs — never mutates the device.
#
# Usage:
#   collector-runner.sh             # fetch -> verify -> run --run (default)
#   collector-runner.sh --check     # fetch + verify only (no execute)
#   collector-runner.sh --local     # run cached last-good without fetching
#   collector-runner.sh --install   # daily LaunchAgent (macOS) / cron (Linux); idempotent.
#                                   # Not on a Mac whose nix-darwin system runs it as a
#                                   # LaunchDaemon (household): there it removes this
#                                   # account's agent instead.
#                                   # Also retires the unverified schedules it supersedes:
#                                   # the short-link `# fleet-audit` cron line and the
#                                   # legacy com.rh7.audit LaunchAgent.
#   collector-runner.sh --uninstall
set -euo pipefail

COLLECTOR="${COLLECTOR:-audit-device.sh}"
RUN_ARGS="${COLLECTOR_RUN_ARGS:---run}"
CACHE_DIR="${COLLECTOR_CACHE_DIR:-$HOME/.cache/fleet-collector}"
LABEL="${COLLECTOR_LABEL:-com.rh7.collector-runner}"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
# Household Macs run this label as a nix-darwin SYSTEM LaunchDaemon (as the
# primary user, modules/darwin/fleet-audit.nix); --install must not add a
# per-account LaunchAgent beside it (two audits a day). Declared by the active
# system, installed in /Library/LaunchDaemons, or loaded — any one counts (a
# partly failed activation can load the daemon before /run/current-system flips).
SYSTEM_DAEMON_PLIST="${COLLECTOR_SYSTEM_DAEMON_PLIST:-/run/current-system/Library/LaunchDaemons/${LABEL}.plist}"
LAUNCHD_DAEMON_PLIST="${COLLECTOR_LAUNCHD_DAEMON_PLIST:-/Library/LaunchDaemons/${LABEL}.plist}"
# Source(s) to self-install THIS runner from when invoked clone-free via
# `curl … | bash`, so a no-clone device gets the gated pull path instead of the
# un-gated audit fallback (rh-device-management#119). PRIMARY is the
# config.rh7labs.com short link (a Vercel rewrite -> raw dotfiles). The built-in
# raw-dotfiles fallback is auto-used ONLY when the primary is this default short
# link (so enrollment survives the short link being undeployed/lagging — the #39
# alias trap). A CUSTOM COLLECTOR_RUNNER_URL (staging/fork) fails closed unless
# the operator also sets COLLECTOR_RUNNER_URL_FALLBACK, so a custom primary's
# transient failure never silently installs main's runner. Both are TLS; the
# AUDIT the runner later pulls is still sha256 + scan + ref gated regardless.
RUNNER_URL_DEFAULT="https://config.rh7labs.com/collector-runner"
RUNNER_RAW_FALLBACK="https://raw.githubusercontent.com/rh7/dotfiles/main/scripts/collector-runner.sh"
RUNNER_URL="${COLLECTOR_RUNNER_URL:-$RUNNER_URL_DEFAULT}"
OS="$(uname -s)"
CACHE="$CACHE_DIR/$COLLECTOR"
# Set by fetch_and_verify to the instance the collector was actually fetched and
# verified against; exported to the collector below so one run cannot straddle two.
RESOLVED_CONFIG_URL=""
RUNNER_SELF="$CACHE_DIR/collector-runner.sh"
LOG="$CACHE_DIR/runner.log"
AGENT_PATH="/etc/profiles/per-user/$(id -un)/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

mkdir -p "$CACHE_DIR"
log() { echo "$(date -u +%FT%TZ) collector-runner: $*" | tee -a "$LOG" >&2; }

# >>> BEGIN SHARED CONFIG-SERVICE RESOLVER >>>
# This block is duplicated VERBATIM in scripts/audit-device.sh and
# scripts/collector-runner.sh, and scripts/tests/find-config-service.test.sh
# fails if the two copies drift.
#
# It cannot be a sourced library. Both scripts are distributed as SINGLE
# SELF-CONTAINED FILES over HTTP: the collector is served as one blob by
# `git show <ref>:scripts/audit-device.sh` (config-service collectors.ts) and
# written to a cache file with no siblings on the device; the runner is fetched
# standalone via `curl ... | bash`. A `source` would break the no-clone path
# that is the entire point of both.
#
# Duplication was NOT the bug. Silent duplication was: collector-runner.sh kept
# the pre-#63 probe-first implementation for two months after audit-device.sh
# was fixed, and nothing noticed. Hence the drift test.
CONFIG_SERVICE_PORT="${CONFIG_SERVICE_PORT:-3456}"
CONFIG_SERVICE_PIN_SYSTEM="${CONFIG_SERVICE_PIN_SYSTEM:-/etc/rh7/config-service}"
CONFIG_SERVICE_PIN_USER="${CONFIG_SERVICE_PIN_USER:-${XDG_CONFIG_HOME:-$HOME/.config}/rh7/config-service}"
# `localhost` is deliberately ABSENT. A host must never default to itself --
# that is bug 1 above, and it is the whole reason this rewrite exists.
#
# This list names the CURRENT authority only, and is updated AT cutover, never
# before. Listing the migration target here early is its own split-brain: a
# staging instance is reachable long before it is authoritative, and every
# unpinned host would silently adopt it the moment the network allowed. That
# nearly happened here -- vps-honcho was first in this list during development
# while a rehearsal instance was already running on it, held back only by an
# unmerged ACL grant (rh7/tailscale-acl#36) that would have opened the path.
#
# Pins are what move the fleet. The migration is: deploy pins -> verify ->
# retire the old instance -> only then repoint this list.
# `rouvens-mac-studio-1` was removed 2026-08-22: verified absent from `tailscale
# status` -- the only Studio node is `rouvens-mac-studio` at 100.100.241.110. A
# dead name here costs a curl timeout on every bootstrap probe.
CONFIG_SERVICE_FALLBACKS="${CONFIG_SERVICE_FALLBACKS:-rouvens-mac-studio Rouvens-Mac-Studio.local 100.100.241.110}"

# A 200 on :3456/api/health used to be accepted as proof. Anything at all
# listening on that port would do. Check the service actually identifies
# itself; it is a cheap guard against pointing the fleet's audit POSTs at some
# unrelated process.
_config_service_answers() {
  local url="$1" body=""
  body=$(curl -sf "${url%/}/api/health" --max-time 2 2>/dev/null) || return 1
  case "$body" in
    *'"service":"config-service"'*) return 0 ;;
    *) return 1 ;;
  esac
}

# First non-comment, non-blank line of a pin file, whitespace stripped.
_config_service_pin() {
  local file="$1" value=""
  [[ -r "$file" ]] || return 1
  value=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$file" 2>/dev/null | grep -m1 . || true)
  [[ -n "$value" ]] || return 1
  printf '%s' "$value"
}

find_config_service() {
  local pin="" source="" host="" url=""

  if [[ -n "${CONFIG_SERVICE_URL:-}" ]]; then
    pin="$CONFIG_SERVICE_URL"; source="\$CONFIG_SERVICE_URL"
  elif pin=$(_config_service_pin "$CONFIG_SERVICE_PIN_SYSTEM"); then
    source="$CONFIG_SERVICE_PIN_SYSTEM"
  elif pin=$(_config_service_pin "$CONFIG_SERVICE_PIN_USER"); then
    source="$CONFIG_SERVICE_PIN_USER"
  fi

  if [[ -n "$pin" ]]; then
    if _config_service_answers "$pin"; then
      printf '%s\n' "${pin%/}"
    else
      # FAIL CLOSED. Falling back to probing here would be the worst possible
      # moment for it: the pinned service is down, so a probe is most likely to
      # find some *other* instance and quietly start writing the fleet's audits
      # into it. A missed audit is recoverable on the next run; a split
      # registry is not obviously wrong until someone goes looking.
      echo "WARN: pinned config service '$pin' (from $source) did not answer — not probing for another instance" >&2
    fi
    return 0
  fi

  # Bootstrap only: this host has never been pinned.
  for host in $CONFIG_SERVICE_FALLBACKS; do
    case "$host" in
      *://*) url="${host%/}" ;;
      *)     url="http://${host}:${CONFIG_SERVICE_PORT}" ;;
    esac
    if _config_service_answers "$url"; then
      echo "WARN: no config-service pin on this host; discovered $url by probing." >&2
      echo "      Pin it:  sudo mkdir -p ${CONFIG_SERVICE_PIN_SYSTEM%/*} && echo $url | sudo tee $CONFIG_SERVICE_PIN_SYSTEM" >&2
      printf '%s\n' "$url"
      return 0
    fi
  done

  # Nothing found. Empty output, exit 0 — see the CONTRACT note above.
  return 0
}
# <<< END SHARED CONFIG-SERVICE RESOLVER <<<

json_field() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)" 2>/dev/null; }
sha_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else sha256sum "$1" | awk '{print $1}'; fi
}

fetch_and_verify() {  # writes $CACHE on success
  local base manifest want clean tmp got
  # The shared resolver's contract is: echo a URL or nothing, and ALWAYS return 0
  # (it must, because audit-device.sh calls it under `set -e`). So test the VALUE,
  # never the exit status -- `|| { ... }` here would be dead code that reads like a
  # guard. An empty result means no pin answered and no fallback responded.
  base="$(find_config_service)"
  [ -n "$base" ] || { log "config service not reachable"; return 1; }
  # Hand the RESOLVED url to the collector so it does not re-resolve independently.
  # Without this the runner can fetch and sha256-verify the collector against one
  # instance while the collector POSTs its audit to another -- the integrity gate
  # evaluated against a server that never receives the data.
  RESOLVED_CONFIG_URL="$base"
  manifest="$(curl -fsS --max-time 15 "$base/api/collector/$COLLECTOR/manifest")" || { log "manifest fetch failed"; return 1; }
  want="$(printf '%s' "$manifest" | json_field 'd.get("sha256","")')"
  clean="$(printf '%s' "$manifest" | json_field 'str(d.get("read_only_scan",{}).get("clean",False)).lower()')"
  [ -n "$want" ] || { log "manifest missing sha256"; return 1; }
  if [ "$clean" != "true" ]; then log "REFUSING: $COLLECTOR failed the server read-only scan"; return 3; fi

  # Defense-in-depth (rh-device-management#99, follow-up to #96): consult the
  # manifest's serving-ref + host-checkout-state fields. Serving is already
  # pinned to origin/main SERVER-side, so these are belt-and-suspenders:
  #   - REFUSE if the server is serving from an unexpected ref (guards a
  #     misconfigured COLLECTOR_REF on the host). Configurable via
  #     COLLECTOR_EXPECTED_REF (default origin/main); set it empty to disable.
  #   - WARN (but proceed) if the host's dotfiles checkout is dirty or off-main
  #     — operator visibility only; the served bytes are still the pinned ref.
  #   - Tolerate older servers that omit ref/branch/dirty (warn-only, no fail).
  local ref branch dirty expected="${COLLECTOR_EXPECTED_REF-origin/main}"
  ref="$(printf '%s' "$manifest" | json_field 'd.get("ref","")')"
  branch="$(printf '%s' "$manifest" | json_field 'd.get("branch","")')"
  dirty="$(printf '%s' "$manifest" | json_field 'str(d.get("dirty","")).lower()')"
  if [ -n "$expected" ] && [ -n "$ref" ] && [ "$ref" != "$expected" ]; then
    log "REFUSING: server serves $COLLECTOR from ref '$ref', expected '$expected' (set COLLECTOR_EXPECTED_REF= to disable)"; return 4
  fi
  if [ -z "$ref" ] && [ -z "$branch" ] && [ -z "$dirty" ]; then
    log "note: server manifest omits ref/branch/dirty (older server) — gating on sha256 + scan only"
  else
    if [ "$dirty" = "true" ]; then
      log "WARNING: host dotfiles checkout is dirty — served bytes are still pinned ${ref:-origin/main}, proceeding"
    fi
    if [ -n "$branch" ] && [ "$branch" != "main" ]; then
      log "WARNING: host dotfiles checkout is on branch '$branch' (not main) — served bytes are still pinned ${ref:-origin/main}, proceeding"
    fi
  fi

  tmp="$(mktemp)"
  curl -fsS --max-time 30 "$base/api/collector/$COLLECTOR" -o "$tmp" || { rm -f "$tmp"; log "script fetch failed"; return 1; }
  got="$(sha_of "$tmp")"
  if [ "$want" != "$got" ]; then rm -f "$tmp"; log "checksum mismatch (want $want, got $got)"; return 2; fi
  mv "$tmp" "$CACHE"
  printf '%s\n' "$want" > "$CACHE.sha256"
  log "fetched $COLLECTOR ok ($want) from $base"
}

# Absolute path to a persistent copy of THIS runner for the scheduled job to
# exec daily. With a real on-disk clone, schedule it in place. When run clone-free
# via `curl … | bash` ($0 is "bash"/stdin, not a readable script), self-install a
# copy into the cache dir and schedule THAT — this is what lets a no-clone device
# get the sha256/scan-gated pull path instead of the un-gated audit fallback
# (rh-device-management#119). The runner script itself updates only on a re-install
# or clone pull; the AUDIT logic it pulls still changes centrally (#83).
resolve_self() {
  # Accept $0 only if it is actually an on-disk collector-runner.sh. A piped
  # invocation sets $0 to the shell — "bash", or "/bin/bash" which IS a readable
  # file — so a bare `[ -f "$0" ]` would hand back the shell binary and the
  # schedule would exec `bash /bin/bash` (collector never runs). Match the name.
  if [ -f "$0" ] && [ -r "$0" ] && [ "$(basename "$0")" = "collector-runner.sh" ]; then
    printf '%s\n' "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    return 0
  fi
  # Clone-free: self-install a persistent copy. Try the primary, then a fallback.
  # The built-in raw-dotfiles fallback is auto-used ONLY when the primary is the
  # default short link; a custom COLLECTOR_RUNNER_URL fails closed unless the
  # operator sets COLLECTOR_RUNNER_URL_FALLBACK explicitly.
  log "no on-disk runner (\$0='$0') — self-installing to $RUNNER_SELF"
  local fallback=""
  if [ -n "${COLLECTOR_RUNNER_URL_FALLBACK:-}" ]; then
    fallback="$COLLECTOR_RUNNER_URL_FALLBACK"
  elif [ "$RUNNER_URL" = "$RUNNER_URL_DEFAULT" ]; then
    fallback="$RUNNER_RAW_FALLBACK"
  fi
  local url
  for url in "$RUNNER_URL" ${fallback:+"$fallback"}; do
    if curl -fsSL --max-time 30 "$url" -o "$RUNNER_SELF" 2>/dev/null; then
      chmod +x "$RUNNER_SELF"
      log "self-installed runner from $url"
      printf '%s\n' "$RUNNER_SELF"
      return 0
    fi
    log "runner fetch failed from $url"
  done
  log "failed to fetch runner (primary $RUNNER_URL${fallback:+, fallback $fallback})"
  return 1
}

# The legacy no-clone daily audit that `audit-device.sh --install` writes when
# there is no ~/dotfiles clone: `t="$(mktemp)" && curl -fsSL
# https://config.rh7labs.com/audit -o "$t" && bash "$t" --run; rm -f "$t" # fleet-audit`.
# It runs whatever the public short link serves, daily, with no sha256 / scan /
# ref gate — exactly what this runner exists to replace. Match ONLY lines that
# carry BOTH the `# fleet-audit` marker and the short-link fetch, so no other
# cron line (including a clone-based `# fleet-audit` line) is ever touched.
SHORTLINK_CRON_RE='(^|[^[:alnum:].-])(https?://)?config\.rh7labs\.com/audit([^[:alnum:]_.-]|$).*#[[:space:]]*fleet-audit([[:space:]]*$)'
LEGACY_AUDIT_LABEL="com.rh7.audit"

# read_crontab — sets CRONTAB_TEXT. Returns 0 when the crontab was read (an
# absent crontab reads as empty) and 1 when it could NOT be read, with the error
# in CRONTAB_ERR. The distinction matters twice over: rewriting an unreadable
# crontab would clobber every existing line, and on macOS 15+ crontab is blocked
# by TCC unless the caller has Full Disk Access (why audit-device.sh schedules a
# LaunchAgent there) — "unreadable" must never read as "no short-link line".
# The error is asked for in a second call, so a good read returns at once: that
# keeps the gap between the last read and the write in write_crontab short.
# The text keeps its blank lines at the end: BusyBox reads them as part of a last
# job that ends in backslashes. $(...) would drop them, so each one that holds
# crontab text ends in a dot, which is taken off again.
CRONTAB_TEXT=""; CRONTAB_ERR=""
read_crontab() {
  CRONTAB_ERR=""
  if CRONTAB_TEXT="$(crontab -l 2>/dev/null && echo .)"; then
    CRONTAB_TEXT="${CRONTAB_TEXT%.}"
    case "$CRONTAB_TEXT" in ""|*$'\n') ;; *) CRONTAB_TEXT="$CRONTAB_TEXT"$'\n' ;; esac
    return 0
  fi
  CRONTAB_TEXT=""
  CRONTAB_ERR="$(crontab -l 2>&1 >/dev/null | head -c 300)" || true
  case "$CRONTAB_ERR" in
    "no crontab for "*|"crontab: no crontab for "*) return 0 ;;        # cronie, Debian, macOS
    "crontab: can't open '"*"': No such file or directory") return 0 ;; # BusyBox
  esac
  return 1
}

# without_lines <grep arguments> — stdin without the matching lines. Fails when
# grep did (exit 2 or more); exit 1 only means that no line is left. LC_ALL=C: in
# a UTF-8 locale GNU grep drops lines with other bytes in them and still exits 0.
without_lines() {
  local rc=0
  LC_ALL=C grep -v "$@" || rc=$?
  [ "$rc" -le 1 ]
}

# write_crontab <text> — replaces the crontab that read_crontab last read. Reads
# it again first and writes nothing when that fails or the text is not the same:
# somebody saved an edit, or one of the reads was cut short. crontab(1) has no
# lock, so an edit saved between this last read and the write is still lost.
write_crontab() {
  local before="$CRONTAB_TEXT"
  read_crontab || return 1
  if [ "$CRONTAB_TEXT" != "$before" ]; then
    CRONTAB_ERR="it changed in the meantime, nothing was written; run this again"
    return 1
  fi
  printf '%s' "$1" | crontab -
}

# RUNNER_OWN_RE is the one whole line --install writes, and the only runner line that
# is ever replaced or removed. The path may hold anything except blanks and the
# characters that end a command or mean something else to cron or the shell, so a
# second command on the line makes it somebody else's. Match it under LC_ALL=C.
RUNNER_OWN_RE='^([0-9]|[12][0-9]) 8 \* \* \* bash /([^[:space:];&|<>()$`\%]*/)?collector-runner\.sh # fleet-collector-runner$'

# report_kept_lines <crontab text> — gives the line numbers (not the text, which can
# hold secrets) of kept lines that mention the runner without being its job.
report_kept_lines() {
  local lines
  lines="$(printf '%s' "$1" | LC_ALL=C grep -nF 'fleet-collector-runner' | cut -d: -f1 | paste -sd ' ' -)" || true
  [ -z "$lines" ] || log "NOTE: kept line(s) $lines of \`crontab -l\`: they mention fleet-collector-runner, but are not the job this tool writes. If one of them runs the audit, delete it with \`crontab -e\`"
}

# macOS: crontab -l ends with exit 0 when it cannot read its file to the end (it takes
# a read error for the end of the file), and it does so every time, so no number of
# equal listings proves that one is complete. Only the file itself does: cat reports
# read errors. crontab -l leaves out up to three comment lines at the very top, where
# crontab(1) puts its own.
CRON_TABS="${COLLECTOR_CRON_TABS:-/usr/lib/cron/tabs}"
listing_is_complete() {
  local file
  file="$(cat "$CRON_TABS/$(id -un)" 2>/dev/null && echo .)" || return 1
  file="$(printf '%s\n' "$file" | LC_ALL=C awk '!body && NR <= 3 && /^#/ { next } { body = 1; print }')"
  [ "$file" = "$CRONTAB_TEXT." ]
}

# crontab_sessions — pids of running crontab(1) processes other than listings: an
# open `crontab -e` above all. Fails when ps does.
crontab_sessions() {
  # shellcheck disable=SC2009 # pgrep cannot tell crontab -e from crontab -l
  ps -A -o pid= -o args= | awk '{ n = split($2, p, "/") } p[n] == "crontab" && !/ -l( |$)/ { print $1 }' | paste -sd ' ' -
}

# rewrite_crontab <text> — the only way this script writes a crontab. Call it after
# read_crontab. Returns 0 only when the new text reads back exactly; otherwise
# CRONTAB_ERR says why, and the status is 2 when macOS cannot prove that the listing
# is complete (then the user has to remove the line by hand).
#
# crontab(1) has no lock, and reading back cannot show an edit that the write itself
# replaced. So look for an open `crontab -e` first, then read again, then write: an
# edit by hand keeps its crontab process open far longer than that takes. What is left
# is another PROGRAM that starts and finishes a crontab write within those few
# milliseconds. On Linux a listing that is cut short the same way every time, exactly
# after a line end, cannot be seen either: users cannot read the file there.
rewrite_crontab() {
  local seen sessions
  if [ "$OS" = "Darwin" ] && ! listing_is_complete; then
    CRONTAB_ERR="the crontab file does not confirm that \`crontab -l\` listed every job (macOS lets only root read it), and a rewrite would delete the missing ones, so nothing was written"
    return 2
  fi
  # The raw text this time: read_crontab adds a missing line end, and crontab(1) does
  # not accept a file without one, so a listing without one was cut short.
  seen="$(crontab -l 2>/dev/null && echo .)" || seen=""
  if [ "${seen%.}" != "$CRONTAB_TEXT" ]; then
    CRONTAB_ERR="it changed in the meantime or its last line is cut off, nothing was written; check \`crontab -l\` and run this again"
    return 1
  fi
  if ! sessions="$(crontab_sessions)"; then
    CRONTAB_ERR="cannot list processes with ps, so an open \`crontab -e\` cannot be ruled out; nothing was written"
    return 1
  fi
  if [ -n "$sessions" ]; then
    CRONTAB_ERR="somebody is editing a crontab (process $sessions), nothing was written; close that editor and run this again"
    return 1
  fi
  if ! write_crontab "$1"; then
    CRONTAB_ERR="${CRONTAB_ERR:-crontab did not accept the new text}"
    return 1
  fi
  if ! read_crontab || [ "$CRONTAB_TEXT" != "$1" ]; then
    CRONTAB_ERR="it does not read back as it was written: it was changed right afterwards, or the write failed; check \`crontab -l\`"
    return 1
  fi
}

# stdin without the short-link lines. In the caller's locale, unlike without_lines:
# under LC_ALL=C the pattern would also take /audit followed by a non-ASCII letter.
# -a keeps lines whose bytes are not valid in that locale.
without_shortlink() {
  local rc=0
  grep -avE "$SHORTLINK_CRON_RE" || rc=$?
  [ "$rc" -le 1 ]
}

crontab_hint() {
  [ "$OS" = "Darwin" ] || return 0
  printf '%s' " — macOS blocks crontab without Full Disk Access: grant it to this terminal (System Settings → Privacy & Security → Full Disk Access) and re-run, or delete the '# fleet-audit' line by hand with \`crontab -e\`"
}

# Remove the superseded unverified schedules once the verified runner schedule is
# in place: on macOS the legacy direct-audit LaunchAgent com.rh7.audit (#38, #83),
# and the short-link cron line (any OS). Leaving either beside the runner means
# two daily audits, one of them ungated. Only called AFTER a successful install,
# so a failed install never leaves the device with no schedule at all. Returns 1
# (loud) when the short-link line could not be ruled out or removed.
retire_legacy_schedules() {
  local filtered removed rc=0
  if [ "$OS" = "Darwin" ]; then
    local legacy_plist="$HOME/Library/LaunchAgents/${LEGACY_AUDIT_LABEL}.plist" legacy_target
    legacy_target="gui/$(id -u)/${LEGACY_AUDIT_LABEL}"
    # The plist on disk, or a job still loaded after its plist was deleted.
    if [ -f "$legacy_plist" ] || launchctl print "$legacy_target" >/dev/null 2>&1; then
      launchctl bootout "$legacy_target" 2>/dev/null \
        || launchctl unload "$legacy_plist" 2>/dev/null \
        || true
      rm -f "$legacy_plist"
      log "retired legacy ${LEGACY_AUDIT_LABEL} LaunchAgent (superseded by $LABEL)"
    fi
  fi
  command -v crontab >/dev/null 2>&1 || return 0
  if ! read_crontab; then
    log "WARNING: cannot read the crontab (${CRONTAB_ERR:-unknown error}), so an unverified short-link '# fleet-audit' line cannot be ruled out$(crontab_hint)"
    return 1
  fi
  if ! filtered="$(printf '%s.\n' "$CRONTAB_TEXT" | without_shortlink)"; then
    log "WARNING: could not filter the crontab, so an unverified short-link '# fleet-audit' line cannot be ruled out"
    return 1
  fi
  if [ "$filtered" != "$CRONTAB_TEXT." ]; then
    removed="$(printf '%s' "$CRONTAB_TEXT" | grep -acE "$SHORTLINK_CRON_RE" || true)"
    rewrite_crontab "${filtered%.}" || rc=$?
    case "$rc" in
      0) log "removed $removed unverified short-link '# fleet-audit' cron line(s) (superseded by $LABEL)" ;;
      2) log "WARNING: the unverified short-link '# fleet-audit' line is STILL scheduled: $CRONTAB_ERR. Delete that line by hand with \`crontab -e\`, then run this again" ;;
      *) log "WARNING: could not rewrite the crontab ($CRONTAB_ERR) — the unverified short-link '# fleet-audit' line is STILL scheduled$(crontab_hint)" ;;
    esac
  fi
  return "$rc"
}

install_schedule() {
  # A household Mac's active nix-darwin system declares this label as a SYSTEM
  # LaunchDaemon that runs the audit as the primary user, logged in or not.
  # Any account's LaunchAgent beside it is a second daily audit: never install
  # one, and remove this account's (an earlier generation's or imperative
  # copy). Never touch the daemon itself — it is root's and nix-darwin's.
  if [ "$OS" = "Darwin" ] && { [ -f "$SYSTEM_DAEMON_PLIST" ] || [ -f "$LAUNCHD_DAEMON_PLIST" ] \
      || launchctl print "system/$LABEL" >/dev/null 2>&1; }; then
    if ! launchctl print "system/$LABEL" >/dev/null 2>&1; then
      log "$LABEL is a system LaunchDaemon on this Mac but launchd has not loaded it — NOT installing a LaunchAgent beside it; re-run the rebuild, or: sudo launchctl bootstrap system $LAUNCHD_DAEMON_PLIST"
      return 1
    fi
    if [ -e "$PLIST" ] || [ -L "$PLIST" ] || launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
      launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null \
        || launchctl unload "$PLIST" 2>/dev/null \
        || true
      rm -f "$PLIST"
      log "removed this account's $LABEL LaunchAgent — the system LaunchDaemon runs the daily audit"
    fi
    log "$LABEL is the nix-declared system LaunchDaemon (system/$LABEL) — no LaunchAgent installed"
    retire_legacy_schedules
    return
  fi
  # Every nix-darwin Mac declares this agent through home-manager
  # (modules/home/profiles/fleet-audit.nix, imported by mkMac — rh-device-management
  # #315). Overwriting it with the imperative plist would silently swap the
  # declared, store-pinned agent for an unmanaged one until the next rebuild
  # (setup.sh calls --install right after activation). So when the ACTIVE
  # home-manager generation ships this label and that exact plist is deployed,
  # (re)load THAT plist instead — a bare "is the label loaded?" check can't tell
  # the declared job from a stale imperative registration left behind by a
  # partially failed activation. If the declared plist is not deployed or won't
  # load, fall through and install the imperative agent so the device keeps
  # auditing; the next rebuild re-asserts the declared agent (same Label).
  local hm_plist="$HOME/.local/state/home-manager/gcroots/current-home/LaunchAgents/${LABEL}.plist"
  if [ "$OS" = "Darwin" ] && [ -f "$hm_plist" ]; then
    local hm_domain hm_out
    hm_domain="gui/$(id -u)"
    if cmp -s "$hm_plist" "$PLIST"; then
      launchctl bootout "$hm_domain/$LABEL" 2>/dev/null || true
      if hm_out="$(launchctl bootstrap "$hm_domain" "$PLIST" 2>&1)" \
        && launchctl print "$hm_domain/$LABEL" >/dev/null 2>&1; then
        log "$LABEL is declared by the active home-manager generation — reloaded the nix-managed agent (no imperative install)"
        retire_legacy_schedules
        return
      fi
      log "declared $LABEL failed to load: ${hm_out:-launchctl print found no job}"
    fi
    log "$LABEL is declared by home-manager but not deployed/loadable as declared — installing the imperative agent so audits keep running (next rebuild restores the declared one)"
  fi
  local self; self="$(resolve_self)" || { log "cannot resolve runner path for schedule — aborting install"; return 1; }
  if [ "$OS" = "Darwin" ]; then
    local hour=8 minute=$(( RANDOM % 30 )) tmp_plist domain bootstrap_output
    domain="gui/$(id -u)"
    mkdir -p "$HOME/Library/LaunchAgents"
    # Write beside the target and replace it atomically. Home Manager may leave
    # $PLIST as a symlink into the read-only Nix store; `cat > "$PLIST"` follows
    # that symlink and fails with EACCES. Replacing the directory entry works for
    # both a managed symlink and an ordinary stale/read-only plist.
    tmp_plist="$(mktemp "$HOME/Library/LaunchAgents/.${LABEL}.XXXXXX")"
    if ! cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>-lc</string><string>bash "${self}"</string></array>
    <key>StartCalendarInterval</key>
    <dict><key>Hour</key><integer>${hour}</integer><key>Minute</key><integer>${minute}</integer></dict>
    <key>EnvironmentVariables</key>
    <dict><key>PATH</key><string>${AGENT_PATH}</string></dict>
    <key>StandardOutPath</key><string>/tmp/${LABEL}.out.log</string>
    <key>StandardErrorPath</key><string>/tmp/${LABEL}.err.log</string>
    <key>RunAtLoad</key><false/>
</dict>
</plist>
PLIST
    then
      rm -f "$tmp_plist"
      log "failed to write temporary LaunchAgent plist"
      return 1
    fi
    # Remove an existing registration by label before replacing its plist.
    # `unload <path>` is deprecated and can return success without removing the
    # service on current macOS; bootout addresses the actual per-user domain.
    launchctl bootout "$domain/$LABEL" 2>/dev/null \
      || launchctl unload "$PLIST" 2>/dev/null \
      || true
    chmod 0644 "$tmp_plist"
    if ! mv -f "$tmp_plist" "$PLIST"; then
      rm -f "$tmp_plist"
      log "failed to replace LaunchAgent plist at $PLIST"
      return 1
    fi
    if ! bootstrap_output="$(launchctl bootstrap "$domain" "$PLIST" 2>&1)"; then
      log "launchctl bootstrap failed for $PLIST: $bootstrap_output"
      return 1
    fi
    launchctl enable "$domain/$LABEL" 2>/dev/null || true
    if ! launchctl print "$domain/$LABEL" >/dev/null 2>&1; then
      log "LaunchAgent bootstrap returned success but $domain/$LABEL is not registered"
      return 1
    fi
    log "installed LaunchAgent $LABEL (daily $(printf '%d:%02d' "$hour" "$minute"))"
  else
    if ! command -v crontab >/dev/null 2>&1; then
      log "cron is not installed — daily audit NOT scheduled (e.g. sudo apt-get install -y cron && sudo systemctl enable --now cron)"
      return 1
    fi
    local min=$(( RANDOM % 30 )) kept line
    line="${min} 8 * * * bash ${self} # fleet-collector-runner"
    # Never write a line that the next --install would not know as its own.
    if ! printf '%s\n' "$line" | LC_ALL=C grep -qE "$RUNNER_OWN_RE"; then
      log "cron cannot run the runner from this path: $self — daily audit NOT scheduled"
      return 1
    fi
    # Never rewrite a crontab we could not read: that would drop every line in it.
    if ! read_crontab; then
      log "REFUSING to rewrite an unreadable crontab (${CRONTAB_ERR:-unknown error}) — daily audit NOT scheduled"
      return 1
    fi
    # One atomic rewrite: drop any prior runner line (idempotent re-install, no
    # duplicates) and the unverified short-link line this replaces; keep every
    # other entry verbatim.
    if ! kept="$(printf '%s.\n' "$CRONTAB_TEXT" | without_lines -E "$RUNNER_OWN_RE" | without_shortlink)"; then
      log "could not filter the crontab, nothing was written — daily audit NOT scheduled"
      return 1
    fi
    kept="${kept%.}"
    if [ "$(printf '%s' "$CRONTAB_TEXT" | grep -acE "$SHORTLINK_CRON_RE" || true)" -gt 0 ]; then
      log "replacing the unverified short-link '# fleet-audit' cron line with $LABEL"
    fi
    if ! rewrite_crontab "${kept}${line}"$'\n'; then
      log "could not update the crontab ($CRONTAB_ERR) — daily audit NOT confirmed as scheduled"
      return 1
    fi
    report_kept_lines "$kept"
    log "installed cron (daily 8:$(printf '%02d' "$min"))"
  fi
  retire_legacy_schedules
}

uninstall_schedule() {
  if [ "$OS" = "Darwin" ]; then
    launchctl unload "$PLIST" 2>/dev/null || true; rm -f "$PLIST"; log "removed LaunchAgent $LABEL"
  else
    command -v crontab >/dev/null 2>&1 || { log "no cron job to remove"; return 0; }
    if ! read_crontab; then
      log "REFUSING to rewrite an unreadable crontab (${CRONTAB_ERR:-unknown error}) — any $LABEL cron line is STILL scheduled"
      return 1
    fi
    local kept
    if ! kept="$(printf '%s.\n' "$CRONTAB_TEXT" | without_lines -E "$RUNNER_OWN_RE")"; then
      log "could not filter the crontab, nothing was written — any $LABEL cron line is STILL scheduled"
      return 1
    fi
    kept="${kept%.}"
    if [ "$kept" = "$CRONTAB_TEXT" ]; then
      log "no cron job to remove"
    elif rewrite_crontab "$kept"; then
      log "removed cron"
    else
      log "could not update the crontab ($CRONTAB_ERR) — the $LABEL cron line may STILL be scheduled"
      return 1
    fi
    report_kept_lines "$kept"
  fi
}

case "${1:-run}" in
  --install)   install_schedule; exit 0 ;;
  --uninstall) uninstall_schedule; exit 0 ;;
  --check)
    if fetch_and_verify; then log "check OK -> $CACHE"; exit 0; else log "check FAILED (rc=$?)"; exit 1; fi ;;
  --local)
    [ -f "$CACHE" ] || { log "no cached collector to run"; exit 1; } ;;
  run|"")
    if ! fetch_and_verify; then
      if [ -f "$CACHE" ]; then log "fetch failed — using cached last-good"; else log "no collector available — skipping"; exit 1; fi
    fi ;;
  *) log "unknown mode: $1"; exit 2 ;;
esac

log "running: bash $CACHE $RUN_ARGS"
# Pin the collector to the same instance this run verified against. In --local mode
# nothing was fetched, so there is nothing to pin and the collector resolves on its
# own -- which is correct, not a gap.
if [ -n "$RESOLVED_CONFIG_URL" ]; then
  export CONFIG_SERVICE_URL="$RESOLVED_CONFIG_URL"
  log "pinning collector to $RESOLVED_CONFIG_URL for this run"
fi
exec bash "$CACHE" $RUN_ARGS
