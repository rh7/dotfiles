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
0 16 * * * (command withheld)'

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
SHORT='24 8 * * * curl -fsSL https://config.rh7labs.com/audit -o "$t" && bash "$t" # fleet-audit'
{ echo 'set -euo pipefail; OS=Linux; LABEL=test; log() { echo "$*"; }; CRONTAB_TEXT=""; CRONTAB_ERR=""'
  grep '^SHORTLINK_[A-Z_]*=\|^LEGACY_AUDIT_LABEL=' "$RUNNER"
  for f in read_crontab without_lines write_crontab crontab_hint retire_legacy_schedules; do fn "$f" "$RUNNER"; done
  echo retire_legacy_schedules; } > "$W/retire.sh"
retire() { reset; printf '%s\n%s\n' "$MINE" "$SHORT" > "$W/tab"; eval "$1"; OUT="$(bash "$W/retire.sh" 2>&1)"; RC=$?; }
# What enroll.sh sees in the same crontab: it must agree with the runner.
ENROLL="$SCRIPTS/enroll.sh"
{ echo 'set -euo pipefail; OS=Linux'; grep '^SHORTLINK_[A-Z_]*=' "$ENROLL"; fn legacy_schedule "$ENROLL"
  echo 'legacy_schedule || echo none'; } > "$W/enroll-check.sh"
enroll_sees() { bash "$W/enroll-check.sh" | cut -d' ' -f1-2; }
retire :
check "short-link clean-up: only that line goes" "$(cat "$W/tab")/$RC" "$MINE/0"
# A longer name is another link, also when it goes on with a letter outside ASCII
# (UTF-8 or Latin-1): the filter runs under LC_ALL=C and sees single bytes.
printf '%s\n' "$MINE" > "$W/keep"
for u in config.rh7labs.com/audit{x,-x,_x,.x,$'\303\251x',$'\351x',$'\342\200\203'} {x,-,.,$'\303\251',$'\351'}config.rh7labs.com/audit; do
  printf '24 8 * * * curl -fsSL %s -o /x/t && bash /x/t # fleet-audit\n' "$u"
done >> "$W/keep"
# So is a path below the link, and a file in a directory with the same name.
for u in https://config.rh7labs.com/audit/{,health,health?x=1} config.rh7labs.com/audit/health /srv/config.rh7labs.com/audit; do
  for s in ' ' $'\342\200\203' $'\302\240'; do printf '24 8 * * * fetch "%s" #%sfleet-audit\n' "$u" "$s"; done
done >> "$W/keep"
# A quote does not end a shell word: these are other addresses and files too.
for u in '"https://config.rh7labs.com/audit"/health' "'https://config.rh7labs.com/audit'x" 'https://config.rh7labs.com/audit\/health' \
  '\"https://config.rh7labs.com/audit\"/health' '/srv/"config.rh7labs.com/audit"' "'/srv/'config.rh7labs.com/audit" 'my"config.rh7labs.com/audit"' 'host:/config.rh7labs.com/audit' \
  {host:,x+,_}config.rh7labs.com/audit https://config.rh7labs.com/audit{:x,=x,+x,@x,~x}; do
  for s in ' ' $'\342\200\203' $'\302\240'; do printf '24 8 * * * fetch %s #%sfleet-audit\n' "$u" "$s"; done
done >> "$W/keep"
kept="$(wc -l < "$W/keep" | tr -d ' ')"
for l in C C.UTF-8; do
  retire 'cat "$W/keep" > "$W/tab"; echo "$SHORT" >> "$W/tab"; export LC_ALL=$l'
  cmp -s "$W/tab" "$W/keep" && good "short-link clean-up, $l: other links are kept" \
    || bad "short-link clean-up, $l: other links are kept" "$(diff "$W/tab" "$W/keep" | od -c | head -5)"
  reset; { cat "$W/keep"; echo "$SHORT"; } > "$W/tab"; act runner-install
  head -n "$kept" "$W/tab" | cmp -s - "$W/keep" && [[ "$(wc -l < "$W/tab")" -eq $((kept + 1)) ]] \
    && good "runner-install, $l: other links are kept, the short link goes" \
    || bad "runner-install, $l: other links are kept, the short link goes" "$(od -c "$W/tab" | tail -5)"
  reset; cp "$W/keep" "$W/tab"
  check "enroll, $l: other links are not the short link" "$(enroll_sees)" none
  # The marker may have any space around it: em space, no-break space.
  for s in $'\342\200\203' $'\302\240'; do
    n="$(printf %s "$s" | od -An -tx1 | tr -d ' ')"
    for marked in "${SHORT% fleet-audit}${s}fleet-audit" "$SHORT$s"; do
      reset; printf '%s\n%s\n' "$MINE" "$marked" > "$W/tab"
      check "enroll, $l: marker with space $n is seen" "$(enroll_sees)" "unverified short-link"
      retire 'printf "%s\n%s\n" "$MINE" "$marked" > "$W/tab"'
      check "short-link clean-up, $l: marker with space $n goes" "$(cat "$W/tab")/$RC" "$MINE/0"
      reset; printf '%s\n%s\n' "$MINE" "$marked" > "$W/tab"; act runner-install
      check "runner-install, $l: marker with space $n goes" \
        "$(grep -c rh7labs "$W/tab")/$(grep -cxF "$MINE" "$W/tab")/$(grep -c '# fleet-collector-runner' "$W/tab")/$RC" 0/1/1/0
    done
  done
  unset LC_ALL
done
# curl takes one to three slashes after the scheme, and the shell drops the quotes.
for u in '"https://config.rh7labs.com/audit"' "'config.rh7labs.com/audit'" 'https://config.rh7labs.com/audit?x=1' 'config.rh7labs.com/audit|sh' 'https://config.rh7labs.com/audit;' '$(curl config.rh7labs.com/audit)' \
  'https:///config.rh7labs.com/audit' 'https:/config.rh7labs.com/audit' 'HTTPS:///"config.rh7labs.com/audit"' '"https:"//config.rh7labs.com/audit' '"config.rh7labs.com/audit"|sh' '\"config.rh7labs.com/audit\"' '$P"config.rh7labs.com/audit"' 'config.rh7labs.com/audit\n'; do
  retire 'printf "%s\n%s\n" "$MINE" "1 8 * * * curl $u # fleet-audit" > "$W/tab"'
  check "short-link clean-up: $u goes" "$(cat "$W/tab")/$RC" "$MINE/0"
  reset; printf '%s\n%s\n' "$MINE" "1 8 * * * curl $u # fleet-audit" > "$W/tab"
  check "enroll: $u is seen" "$(enroll_sees)" "unverified short-link"
done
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
