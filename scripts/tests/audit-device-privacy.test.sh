#!/usr/bin/env bash
# rh7/dotfiles#176: what the audit uploads about git and cron, and when the two
# single-file scripts may rewrite a crontab.
#
#   * no git config section, and no secret from a crontab in the payload;
#   * the three fleet audit jobs are still recognised by config-service;
#   * a crontab that cannot be read or filtered, or that changed since it was
#     read, is never written.
#
# `crontab`, `git`, `uname` and `launchctl` are stubs, both on PATH and as
# exported functions. The functions are what keep this safe: audit-device.sh
# exports a PATH of its own that puts /usr/bin before any stub directory, so with
# PATH stubs alone it would rewrite the REAL crontab of whoever runs this test.
#
# Run: bash scripts/tests/audit-device-privacy.test.sh
set -uo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
AUDIT="$SCRIPTS/audit-device.sh"
RUNNER="$SCRIPTS/collector-runner.sh"
command -v python3 >/dev/null || { echo "FATAL: needs python3" >&2; exit 1; }
W="$(mktemp -d)" || exit 1  # an empty W would aim the stubs at the real /bin
trap 'rm -rf "$W"' EXIT

pass=0; fail=0
good() { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; printf '      %s\n' "$2"; fail=$((fail+1)); }
check() { if [[ "$2" == "$3" ]]; then good "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }

# crontab stub. `-l` prints $W/tab, or fails with $W/read-error when that exists;
# `-` replaces $W/tab and leaves $W/wrote behind. $W/after-read is shell code that
# runs once, right after the first `-l`: what happens between read and write.
mkdir -p "$W/bin" "$W/home"
cat > "$W/bin/crontab" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  -l) rc=0
      if [ -f "$W/read-error" ]; then cat "$W/read-error" >&2; rc=1
      elif [ -f "$W/tab" ]; then cat "$W/tab"
      elif [ -f "$W/no-tab-text" ]; then cat "$W/no-tab-text" >&2; rc=1
      else echo "no crontab for tester" >&2; rc=1; fi
      if [ -f "$W/after-read" ]; then
        mv "$W/after-read" "$W/hook"; cd "$W"; . "$W/hook"
      fi
      exit \$rc ;;
  *)  touch "$W/wrote"; cat > "$W/tab" ;;
esac
EOF
# git stub: a global config that carries a credential.
cat > "$W/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$*" in *config*) echo "url.https://x:SECRET-git-url@github.com/.insteadof=https://github.com/"; echo "http.extraheader=AUTHORIZATION: SECRET-git-header" ;; esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho Linux\n' > "$W/bin/uname"
printf '#!/usr/bin/env bash\nexit 1\n' > "$W/bin/launchctl"
chmod +x "$W/bin/"*
export STUBS="$W/bin"
crontab()   { "$STUBS/crontab" "$@"; }
git()       { "$STUBS/git" "$@"; }
uname()     { "$STUBS/uname" "$@"; }
launchctl() { "$STUBS/launchctl" "$@"; }
# With $W/grep-fails, a filtering `grep -v` dies after its first line. The real one
# is called by its path: in bash 3.2 a failing `command grep` ends a `set -e` script,
# even inside an `if`.
REAL_GREP="$(type -P grep)"; export REAL_GREP
grep() {
  if [ -f "$STUBS/../grep-fails" ]; then
    case " $* " in *" -v"*) head -n 1; return 2 ;; esac
  fi
  "$REAL_GREP" "$@"
}
export -f crontab git uname launchctl grep
# A bash can be built or started so that it ignores exported functions. The scripts
# below would then reach the real crontab, so check first, with the bash they run in.
for f in crontab git uname launchctl grep; do
  [[ "$(bash -c "type -t $f")" == function ]] \
    || { echo "FATAL: this bash ignores exported functions; not running against the real $f" >&2; exit 1; }
done

reset() { rm -f "$W/tab" "$W/read-error" "$W/wrote" "$W/after-read" "$W/no-tab-text" "$W/grep-fails"; }
wrote() { [[ -f "$W/wrote" ]] && echo yes || echo no; }

# fn <name> [script] — one function, cut out to run on its own: collecting the
# whole audit would read this machine.
fn() { awk -v f="$1() {" 'index($0,f)==1{p=1} p{print} p&&/^}/{exit}' "${2:-$AUDIT}"; }

echo "git config"
check "no git config collector" "$(grep -c 'collect_git_config' "$AUDIT")" 0
check "no git config section in the payload" "$(grep -c 'SECTION: git_config' "$AUDIT")" 0
check "no global git config read anywhere" "$(grep -cE "git config --global --list|'config', '--global', '--list'" "$AUDIT")" 0

echo ""
echo "cron lines in the payload"
fn collect_crontabs > "$W/collect.sh"; echo 'collect_crontabs' >> "$W/collect.sh"
[[ "$(wc -l < "$W/collect.sh")" -gt 20 ]] && good "collect_crontabs found" || bad "collect_crontabs found" "not in $AUDIT"
# config-service refuses to serve a script with a line like these, even in a string,
# and devices then keep running their old copy. Two rules of scanCollectorSource
# (rh7/rh-device-management services/config-service/src/collectors.ts).
check "no line the server's read-only scan rejects" "$(sed 's/#.*//' "$W/collect.sh" \
  | grep -cE '(^|[^[:alnum:]_])(shutdown|reboot|halt)([^[:alnum:]_]|$)|(curl|wget)[^|]*\|[[:space:]]*(bash|sh|zsh)([^[:alnum:]_]|$)')" 0
# collect <crontab text> -> user_crontab entries, one per line
collect() {
  reset; printf '%s\n' "$1" > "$W/tab"
  PATH="$W/bin:$PATH" bash "$W/collect.sh" > "$W/json"
  python3 -c 'import json,sys; [print(e) for e in json.load(open(sys.argv[1]))["user_crontab"]]' "$W/json"
}

# Put together at run time: the pre-push secret scan takes the whole header for a real one.
scheme=Bearer
collect 'API_TOKEN=SECRET-env
"QUOTED NAME" = SECRET-env-quoted
  # indented comment SECRET-comment
*/5 * * * * curl -H "Authorization: '"$scheme"' SECRET-arg" https://u:SECRET-url@example.test/x
0 2 * * 1-5 TOKEN=SECRET-prefix OTHER="SECRET two" /opt/jobs/backup.sh --password SECRET-flag
0 3 * * * T="$(get "a SECRET-nested b")" run-it
0 4 * * * T=`cat SECRET-tick` run-it
0 5 * * * https://SECRET-command@example.test
@daily /usr/bin/report --key=SECRET-daily
@SECRET-schedule something
not-a-cron-line SECRET-junk
0 6 * * * (HOOK=https://hooks.example.test/T0/SECRETpath /opt/n.sh)
0 7 * * * URL=https://h/$ID/SECRETpath run
@reboot /opt/SECRET-boot --now
0 8 * * * /opt/notify%https://hooks.example.test/T0/SECRETstdin
0 9 * * * A=x%y/SECRETstdin run
0 10 * * * /opt/notify>/var/x/SECRETredirect
0 11 * * * /opt/notify;/opt/SECRETchain
0 12 * * * https://hooks.example.test/T0/SECRETurl
0 13 * * * $HOME/bin/sync.sh SECRET
0 14 * * * T=abc SECRETnbsp run
0 15 * * *   SECRETnbsp
0 16 * * * Aé=x SECRETname
0 17 * * * /opt/backup --window \
0 1 2 3 4 SECRETcontinued
T=x'$'\r''0 17 * * * SECRETcr tail' > "$W/out"
check "no secret anywhere in the section" "$(grep -c SECRET "$W/json")" 0
check "each job keeps its schedule and command name, nothing else" "$(cat "$W/out")" '*/5 * * * * curl
0 2 * * 1-5 backup.sh
0 3 * * * (command withheld)
0 4 * * * (command withheld)
0 5 * * * (command withheld)
@daily report
(schedule withheld) (command withheld)
(schedule withheld) (command withheld)
0 6 * * * (command withheld)
0 7 * * * (command withheld)
(schedule withheld) (command withheld)
0 8 * * * notify
0 9 * * * (command withheld)
0 10 * * * (command withheld)
0 11 * * * (command withheld)
0 12 * * * (command withheld)
0 13 * * * sync.sh
0 14 * * * (command withheld)
0 15 * * * (command withheld)
0 16 * * * (command withheld)
0 17 * * * backup
(schedule withheld) (command withheld)'

# BusyBox joins lines that end in a backslash, also through a blank line.
check "continued lines: no argument is taken for a schedule" "$(collect '0 1 * * * /opt/a \
4711 1 2 3 4 caf'$'\351''
0 2 * * * /opt/b \\

4711 1 2 3 4 x
0 3 * * * /opt/c \
4711 1 2 3 4 bash /x/audit-device.sh
0 4 * * * /opt/d')" '0 1 * * * a
(schedule withheld) (command withheld)
0 2 * * * b
(schedule withheld) (command withheld)
0 3 * * * c
(schedule withheld) bash audit-device.sh # fleet-audit
0 4 * * * d'

# /etc/crontab carries a user field; the path is fixed, so trim() runs directly.
sed -n "/<<'PY'/,/^PY\$/p" "$W/collect.sh" | sed '1d;$d' | sed '/^result = {}/,$d' > "$W/trim.py"
echo 'print(chr(10).join(jobs("SHELL=/bin/sh\n17 * * * * root cd / && run-parts --token SECRET /etc/cron.hourly\n5 8 * * * dev bash /home/dev/collector-runner.sh SECRET", True)))' >> "$W/trim.py"
check "system crontab lines lose the user field and arguments" "$(python3 "$W/trim.py")" '17 * * * * cd
5 8 * * * bash collector-runner.sh # fleet-collector-runner'

echo ""
echo "fleet audit jobs stay recognisable"
# mechanism <line> — the per-line test of config-service's classifyAuditMechanism
# (rh7/rh-device-management services/config-service/src/audit-coverage.ts).
mechanism() {
  python3 - "$1" <<'PY'
import re, sys
l = sys.argv[1]
if re.search(r'config\.rh7labs\.com/', l, re.I) and re.search(r'\b(curl|wget)\b', l, re.I) and re.search(r'\b(ba|z)?sh\b', l):
    print('unverified-shortlink')
elif re.search(r'collector-runner\.sh', l): print('verified-runner')
elif re.search(r'audit-device\.sh', l): print('legacy-agent')
else: print('none')
PY
}
# same <description> <mechanism> <cron line> — recognised before and after trimming
same() {
  local got; got="$(collect "$3")"
  check "$1: raw line" "$(mechanism "$3")" "$2"
  check "$1: uploaded line" "$(mechanism "$got")" "$2"
  check "$1: no argument uploaded" "$(grep -c SECRET <<<"$got")" 0
}
same "collector-runner" verified-runner \
  '14 8 * * * K=SECRET bash /home/SECRET/.cache/fleet-collector/collector-runner.sh # fleet-collector-runner'
same "local audit" legacy-agent \
  '5 8 * * * bash /home/SECRET/dotfiles/scripts/audit-device.sh --run # fleet-audit'
same "download-then-run audit" unverified-shortlink \
  '24 8 * * * t="$(mktemp)" && curl -fsSL -H SECRET https://config.rh7labs.com/audit -o "$t" && bash "$t" --run; rm -f "$t" # fleet-audit'
same "piped audit" unverified-shortlink \
  '@daily wget -qO- https://config.rh7labs.com/audit?k=SECRET | sh -s -- --run'
same "unrelated job" none '*/10 * * * * curl -H "Bearer SECRET" http://localhost:8002/api/ingest'

echo ""
echo "crontab rewrites"
# act <audit-install|audit-uninstall|runner-install|runner-uninstall> -> OUT, RC
act() {
  local env=(env HOME="$W/home" PATH="$W/bin:$PATH" COLLECTOR_CACHE_DIR="$W/home/cache"
    CONFIG_SERVICE_URL=http://127.0.0.1:9 COLLECTOR_LAUNCHD_DAEMON_PLIST="$W/none.plist")
  case "$1" in
    audit-install)    OUT="$("${env[@]}" bash "$AUDIT" --install 2>&1 </dev/null)" ;;
    audit-uninstall)  OUT="$("${env[@]}" bash "$AUDIT" --uninstall 2>&1 </dev/null)" ;;
    runner-install)   OUT="$("${env[@]}" bash "$RUNNER" --install 2>&1 </dev/null)" ;;
    runner-uninstall) OUT="$("${env[@]}" bash "$RUNNER" --uninstall 2>&1 </dev/null)" ;;
  esac
  RC=$?
}
MINE='0 1 * * * my-own-job --keep "this line"'
AUDIT_LINE='5 8 * * * bash /x/audit-device.sh --run # fleet-audit'
RUNNER_LINE='14 8 * * * bash /x/collector-runner.sh # fleet-collector-runner'

for a in audit-install audit-uninstall runner-install runner-uninstall; do
  reset; printf '%s\n' "$MINE" > "$W/tab"; echo "crontab: Operation not permitted" > "$W/read-error"
  act "$a"
  check "$a, unreadable crontab: nothing written" "$(wrote)" no
  [[ $RC -ne 0 ]] && good "$a, unreadable crontab: fails" || bad "$a, unreadable crontab: fails" "rc 0: $OUT"
  grep -q "Operation not permitted" <<<"$OUT" \
    && good "$a, unreadable crontab: says why" || bad "$a, unreadable crontab: says why" "$OUT"
done
reset; : > "$W/read-error"; act audit-install
check "a read that fails without a message also writes nothing" "$(wrote)" no
reset; echo "crontab: /etc/pam.d: denied, no crontab access" > "$W/read-error"; act audit-install
check "an error that only mentions 'no crontab' also writes nothing" "$(wrote)" no
reset; echo "no crontab access" > "$W/read-error"; act audit-install
check "an error that only starts with 'no crontab' also writes nothing" "$(wrote)" no

# Between the read and the write: somebody saves an edit, or reads start to fail.
NEW='0 9 * * * saved-just-now'
for a in audit-install audit-uninstall runner-install runner-uninstall; do
  [[ "$a" == audit-* ]] && line="$AUDIT_LINE" || line="$RUNNER_LINE"
  reset; printf '%s\n%s\n' "$MINE" "$line" > "$W/tab"; echo "echo '$NEW' >> tab" > "$W/after-read"
  act "$a"
  check "$a, crontab edited meanwhile: the edit survives" "$(cat "$W/tab")" "$MINE
$line
$NEW"
  check "$a, crontab edited meanwhile: nothing written" "$(wrote)" no
  [[ $RC -ne 0 ]] && grep -q "changed in the meantime" <<<"$OUT" \
    && good "$a, crontab edited meanwhile: fails and says why" || bad "$a, crontab edited meanwhile: fails and says why" "rc $RC: $OUT"
  reset; printf '%s\n%s\n' "$MINE" "$line" > "$W/tab"; echo "echo 'crontab: I/O error' > read-error" > "$W/after-read"
  act "$a"
  check "$a, second read fails: nothing written" "$(wrote)/$([[ $RC -ne 0 ]] && echo fails)" no/fails

  # A filter that dies has not said "nothing is left".
  reset; printf '%s\n%s\n' "$MINE" "$line" > "$W/tab"; touch "$W/grep-fails"
  act "$a"
  check "$a, filter dies: nothing written, fails" "$(wrote)/$([[ $RC -ne 0 ]] && echo fails)" no/fails
  grep -qE "Removed audit cron|removed cron|[Ii]nstalled" <<<"$OUT" \
    && bad "$a, filter dies: reports no success" "$OUT" || good "$a, filter dies: reports no success"

  # GNU grep in a UTF-8 locale drops a line with a Latin-1 byte, and exits 0.
  reset; printf '# caf\351\n%s\n# \374ber\n' "$MINE" > "$W/keep"; { cat "$W/keep"; echo "$line"; } > "$W/tab"
  LC_ALL=C.UTF-8 act "$a"
  head -n 3 "$W/tab" | cmp -s - "$W/keep" \
    && good "$a: lines that are not UTF-8 are kept" || bad "$a: lines that are not UTF-8 are kept" "$(od -c "$W/tab" | head -5)"
done
for a in audit-install runner-install; do
  reset; echo "echo '$NEW' > tab" > "$W/after-read"; act "$a"
  check "$a, first crontab saved meanwhile: it survives" "$(cat "$W/tab")/$(wrote)" "$NEW/no"
  reset; echo "crontab: can't open 'tester': No such file or directory" > "$W/no-tab-text"; act "$a"
  check "$a, no crontab on BusyBox: exactly one line written" "$(grep -c '# fleet-' "$W/tab" 2>/dev/null)/$RC" 1/0
done

# The runner's third rewrite: the short-link line it replaces.
SHORT='24 8 * * * t="$(mktemp)" && curl -fsSL https://config.rh7labs.com/audit -o "$t" && bash "$t" --run; rm -f "$t" # fleet-audit'
SHORT_PIPED='5 8 * * * curl -fsSL https://config.rh7labs.com/audit | bash -s -- --run # fleet-audit'
{ echo 'set -euo pipefail; OS=Linux; LABEL=test; log() { echo "$*"; }; CRONTAB_TEXT=""; CRONTAB_ERR=""'
  grep -e '^SHORTLINK_[A-Z_]*=' -e '^LEGACY_AUDIT_LABEL=' "$RUNNER"
  for f in read_crontab without_lines write_crontab crontab_hint retire_legacy_schedules; do fn "$f" "$RUNNER"; done
  echo retire_legacy_schedules; } > "$W/retire.sh"
retire() { reset; printf '%s\n%s\n' "$MINE" "$SHORT" > "$W/tab"; eval "$1"; OUT="$(bash "$W/retire.sh" 2>&1)"; RC=$?; }
# What enroll.sh sees in the same crontab: it must agree with the runner.
ENROLL="$SCRIPTS/enroll.sh"
{ echo 'set -euo pipefail; OS=Linux'; grep '^SHORTLINK_[A-Z_]*=' "$ENROLL"; fn legacy_schedule "$ENROLL"
  echo 'legacy_schedule || echo none'; } > "$W/enroll-check.sh"
enroll_sees() { bash "$W/enroll-check.sh" | cut -d' ' -f1-2; }
# The current form as the script writes it, so the pattern cannot drift from it.
written="$(HOME="$W/none" bash -c "SCRIPT_URL=https://config.rh7labs.com/audit; $(fn build_audit_cmd); build_audit_cmd")"
check "the test uses the job audit-device.sh writes" "24 8 * * * $written # fleet-audit" "$SHORT"
# Jobs that are not ours: another host, no marker, no host.
{ echo "$MINE"
  echo '1 8 * * * curl -fsSL https://backup.rh7labs.com/audit -o /x/y # fleet-audit'
  echo '1 8 * * * curl -fsSL https://my-config.rh7labs.com/audit -o /x/y # fleet-audit'
  echo '1 8 * * * curl -fsS https://config.rh7labs.com/audit/health # mine'
  printf '# caf\351\n'; } > "$W/keep"
# Jobs with the host and the marker that the script did not write. Reading them with
# a pattern has deleted somebody's job or missed an audit in each earlier version.
{ for s in ' ' '' $'\342\200\203' $'\302\240'; do
    printf '%s\n' "${SHORT% fleet-audit}${s}fleet-audit" "1 8 * * * curl -fsS https://config.rh7labs.com/audit/health #${s}fleet-audit"
  done | grep -vxF "$SHORT"
  printf '%s # fleet-audit\n' '1 8 * * * suffix=/health; curl "https://config.rh7labs.com/audit"$suffix' \
    '1 8 * * * curl "https":/config.rh7labs.com/audit | bash' \
    '1 8 * * * curl "https://monitor.example/check?target=https:/config.rh7labs.com/audit"' \
    '1 8 * * * curl "https://config.rh7labs.com/audit"/health' '1 8 * * * curl https:///config.rh7labs.com/audit | sh' \
    '1 8 * * * P=https://; curl $P"config.rh7labs.com/audit" | sh' '@daily curl -fsSL https://config.rh7labs.com/audit | bash -s -- --run' \
    '1 9 * * * curl -fsSL https://config.rh7labs.com/audit | bash -s -- --run'
  printf '%s\n' "#$SHORT" "4$SHORT_PIPED" "0$SHORT_PIPED" "$SHORT x" "$SHORT " "  $SHORT" "$SHORT_PIPED; next # fleet-audit"
  printf '1 8 * * * echo \351; curl config.rh7labs.com/audit | sh # fleet-audit\n'; } > "$W/unclear"
kept="$(wc -l < "$W/keep" | tr -d ' ')"
for l in C C.UTF-8; do
  export LC_ALL=$l
  retire 'cat "$W/keep" > "$W/tab"; printf "%s\n" "$SHORT" "$SHORT_PIPED" >> "$W/tab"'
  cmp -s "$W/tab" "$W/keep" && [[ $RC -eq 0 ]] && good "short-link clean-up, $l: both written forms go, the rest stays" \
    || bad "short-link clean-up, $l: both written forms go, the rest stays" "rc $RC: $OUT $(diff "$W/tab" "$W/keep" | od -c | head -5)"
  reset; { cat "$W/keep"; printf '%s\n' "$SHORT" "$SHORT_PIPED"; } > "$W/tab"
  check "enroll, $l: a written form is seen" "$(enroll_sees)" "unverified short-link"
  act runner-install
  head -n "$kept" "$W/tab" | cmp -s - "$W/keep" && [[ "$(wc -l < "$W/tab")" -eq $((kept + 1)) && $RC -eq 0 ]] \
    && good "runner-install, $l: both written forms go, the rest stays" \
    || bad "runner-install, $l: both written forms go, the rest stays" "rc $RC: $OUT"
  reset; cp "$W/keep" "$W/tab"
  check "enroll, $l: other jobs are not the short link" "$(enroll_sees)" none
  n=0
  while IFS= read -r job; do
    n=$((n+1))
    retire 'printf "%s\n%s\n%s\n" "$MINE" "$SHORT" "$job" > "$W/tab"'
    check "unclear job $n, $l: clean-up keeps it, gives its line, fails" \
      "$(cat "$W/tab")/$RC/$(grep -c 'line(s) 2 of' <<<"$OUT")" "$MINE"$'\n'"$job/1/1"
    check "unclear job $n, $l: enroll sees it" "$(enroll_sees)" "unverified short-link"
    reset; printf '%s\n%s\n' "$MINE" "$job" > "$W/tab"; act runner-install
    check "unclear job $n, $l: runner-install keeps it, adds the runner, fails" \
      "$(head -n 2 "$W/tab")/$(grep -c '# fleet-collector-runner' "$W/tab")/$([[ $RC -ne 0 ]] && echo fails)" "$MINE"$'\n'"$job/1/fails"
  done < "$W/unclear"
  unset LC_ALL
done
check "every unclear job was tried" "$n" 23
retire 'echo "echo \"$NEW\" >> tab" > "$W/after-read"'
check "short-link clean-up, crontab edited meanwhile: nothing written, warns" "$(wrote)/$RC/$(grep -c WARNING <<<"$OUT")" no/1/1
retire 'touch "$W/grep-fails"'
check "short-link clean-up, filter dies: nothing written, warns" "$(wrote)/$RC/$(grep -c WARNING <<<"$OUT")" no/1/1

for f in read_crontab without_lines write_crontab; do
  [[ -n "$(fn "$f")" && "$(fn "$f")" == "$(fn "$f" "$RUNNER")" ]] \
    && good "$f is the same in both scripts" || bad "$f is the same in both scripts" "keep them in step"
done

for a in audit-install runner-install; do
  reset; act "$a"
  check "$a, no crontab for user: exactly one line written" "$(grep -c '# fleet-' "$W/tab" 2>/dev/null)/$RC" 1/0
  reset; printf '%s\n%s\n%s\n' "$MINE" "$AUDIT_LINE" "$RUNNER_LINE" > "$W/tab"; act "$a"
  check "$a: other lines are kept" "$(grep -cxF "$MINE" "$W/tab")" 1
done
# BusyBox reads the blank line as part of the job, so dropping it changes the job.
printf '%s\n' '0 2 * * * job \\' '' > "$W/keep"
for a in audit-install audit-uninstall runner-install runner-uninstall retire; do
  case "$a" in audit-*) line="$AUDIT_LINE" ;; runner-*) line="$RUNNER_LINE" ;; *) line="$SHORT" ;; esac
  reset; { echo "$line"; cat "$W/keep"; } > "$W/tab"
  if [[ "$a" == retire ]]; then OUT="$(bash "$W/retire.sh" 2>&1)"; RC=$?; else act "$a"; fi
  if [[ "$a" == *-install ]]; then sed '$d' "$W/tab"; else cat "$W/tab"; fi | cmp -s - "$W/keep" && [[ $RC -eq 0 ]] \
    && good "$a: blank lines at the end stay" || bad "$a: blank lines at the end stay" "rc $RC: $OUT $(od -c "$W/tab" | head -12)"
done
for a in audit-uninstall runner-uninstall; do
  [[ "$a" == audit-* ]] && line="$AUDIT_LINE" || line="$RUNNER_LINE"
  reset; act "$a"
  check "$a, no crontab for user: succeeds, nothing written" "$(wrote)/$RC" no/0
  reset; printf '%s\n' "$MINE" > "$W/tab"; act "$a"
  check "$a, no fleet line: nothing written" "$(wrote)/$RC" no/0
  reset; printf '%s\n%s\n' "$MINE" "$line" > "$W/tab"; act "$a"
  check "$a: only the fleet line goes" "$(cat "$W/tab")/$RC" "$MINE/0"
  reset; printf '%s\n' "$line" > "$W/tab"; act "$a"
  check "$a, fleet line is the only line: crontab ends empty" "$(cat "$W/tab")/$RC" /0
done

echo ""
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
