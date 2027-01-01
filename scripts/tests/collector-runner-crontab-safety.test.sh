#!/usr/bin/env bash
# collector-runner.sh --install / --uninstall must never lose somebody else's cron
# job (#186, #187):
#   - only the exact line --install writes is its own; a job that merely mentions
#     `fleet-collector-runner` stays, and its line number is reported;
#   - a listing that was cut short never authorises a rewrite. On macOS, where
#     `crontab -l` exits 0 after a read error, the crontab file itself is the proof;
#   - an edit saved while the runner works is never replaced, at whatever point it
#     lands, and an edit right after the write is reported instead of called success.
#
# Run: ./scripts/tests/collector-runner-crontab-safety.test.sh
#
# The crontab is a file in a sandbox HOME; crontab, ps, uname and launchctl are stubs
# on PATH. The stub counts its calls, so a test can act just before the n-th one.
#
# Stubs and hooks are written unexpanded, and hooks replace the crontab on purpose.
# shellcheck disable=SC2016,SC2094,SC1090

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/scripts/collector-runner.sh"

pass=0; fail=0
good() { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n      %s\n' "$1" "$2"; fail=$((fail+1)); }
check() { if [ "$2" = "$3" ]; then good "$1"; else bad "$1" "want: $3 | got: $2 | rc=$RC out: $OUT"; fi; }

W="$(mktemp -d)" || exit 1
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/home/Library/LaunchAgents" "$W/tabs"
T="$W/tab"          # the crontab
export W T

# Files that steer it: before-<n> is run before call n; cut-<n> / cut holds the number
# of bytes call n / every call lists (exit 0, like a real read error).
cat > "$W/bin/crontab" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$W/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$W/calls"
if [ -f "$W/before-$n" ]; then . "$W/before-$n"; fi
case "${1:-}" in
  -l) [ -f "$W/deny-read" ] && { echo "crontab: Operation not permitted" >&2; exit 1; }
      [ -f "$T" ] || { echo "no crontab for $(id -un)" >&2; exit 1; }
      cut="$(cat "$W/cut-$n" "$W/cut" 2>/dev/null | head -n 1)"
      if [ -n "$cut" ]; then head -c "$cut" "$T"; else cat "$T"; fi ;;
  -)  cat > "$W/new.$$"
      [ -f "$W/deny-write" ] && { rm -f "$W/new.$$"; echo "crontab: refused" >&2; exit 1; }
      echo "$n" >> "$W/wrote"
      if [ -f "$W/lose-write" ]; then rm -f "$W/new.$$"; else mv "$W/new.$$" "$T"; fi ;;
  *)  exit 2 ;;
esac
EOF
cat > "$W/bin/ps" <<'EOF'
#!/usr/bin/env bash
[ -f "$W/ps-fails" ] && exit 1
echo "    1 /sbin/init"; echo "   77 vim notes-about-crontab -e"; echo "   78 /usr/bin/crontab -l"
[ -f "$W/session" ] && cat "$W/session"
exit 0
EOF
printf '#!/usr/bin/env bash\necho "${STUB_OS:-Linux}"\n' > "$W/bin/uname"
# launchctl: an agent is loaded once it was bootstrapped.
printf '#!/usr/bin/env bash\ncase "$1" in bootstrap) touch "$W/loaded" ;; print) [ -f "$W/loaded" ] || exit 113 ;; esac\n' > "$W/bin/launchctl"
chmod +x "$W/bin"/*

RUNNER="$W/home/collector-runner.sh"; cp "$SRC" "$RUNNER"
run() { # <os> <mode> [runner path]
  env HOME="$W/home" STUB_OS="$1" PATH="$W/bin:$PATH" COLLECTOR_CRON_TABS="$W/tabs" \
    COLLECTOR_SYSTEM_DAEMON_PLIST="$W/none" COLLECTOR_LAUNCHD_DAEMON_PLIST="$W/none" \
    bash "${3:-$RUNNER}" "$2" </dev/null 2>&1
}
act() { OUT="$(run "$@")"; RC=$?; }
reset() { rm -f "$T" "$W"/before-* "$W"/cut* "$W"/calls "$W"/wrote "$W"/deny-* "$W"/lose-write "$W"/session "$W"/ps-fails "$W"/tabs/*; OUT=""; RC=""; }
wrote() { if [ -f "$W/wrote" ]; then echo yes; else echo no; fi; }
failed() { if [ "$RC" -ne 0 ]; then echo fails; else echo ok; fi; }
said() { if grep -qF -- "$1" <<<"$OUT"; then echo said; else echo "not said"; fi; }
kept_all() { # every line of $W/mine is still there, in order, byte for byte
  LC_ALL=C grep -vxE '[0-9]+ 8 \* \* \* bash [^ ]*/collector-runner\.sh # fleet-collector-runner' "$T" | cmp -s - "$W/mine" && echo kept || echo LOST
}

# Never aim at the real crontab.
[ "$(PATH="$W/bin:$PATH" command -v crontab)" = "$W/bin/crontab" ] || { echo "stub is not in place" >&2; exit 1; }

OWN='14 8 * * * bash /x/collector-runner.sh # fleet-collector-runner'
SHORT='17 8 * * * t="$(mktemp)" && curl -fsSL https://config.rh7labs.com/audit -o "$t" && bash "$t" --run; rm -f "$t" # fleet-audit'
JOB='0 3 * * * /usr/local/bin/backup.sh --nightly'
NEW='5 5 * * * /home/u/just-added.sh'
MENTIONS=(
  '0 4 * * * tar czf /b/runner.tgz /etc/fleet-collector-runner'
  '# fleet-collector-runner: see the wiki'
  '30 6 * * * /home/u/check.sh # fleet-collector-runner'
  '14 8 * * * bash /x/collector-runner.sh # fleet-collector-runner (mine)'
  '14 8 * * * /home/u/job.sh; bash /x/collector-runner.sh # fleet-collector-runner'
  '14 8 * * * bash /x/job.sh;/x/collector-runner.sh # fleet-collector-runner'
  '14 8 * * * bash /x/job.sh && bash /x/collector-runner.sh # fleet-collector-runner'
  '14 8 * * * bash /x/not-collector-runner.sh # fleet-collector-runner'
  '45 8 * * * bash /x/collector-runner.sh # fleet-collector-runner'
  '14 9 * * * bash /x/collector-runner.sh # fleet-collector-runner'
  '#14 8 * * * bash /x/collector-runner.sh # fleet-collector-runner'
)

echo "ownership: only the exact line --install writes"
for m in "${MENTIONS[@]}"; do
  printf '%s\n' "$JOB" "$m" > "$W/mine"
  for mode in --install --uninstall; do
    reset; { cat "$W/mine"; echo "$OWN"; } > "$T"; act Linux $mode
    lines="$(wc -l < "$T" | tr -d ' ')"
    { [ $mode = --install ] && want=3; } || want=2
    check "$mode keeps and reports: $m" \
      "$(head -n 2 "$T" | cmp -s - "$W/mine" && echo kept)/$lines/$(said 'kept line(s) 2 of')/$RC" "kept/$want/said/0"
    grep -qF '/x/collector-runner.sh' <<<"$OUT" && bad "$mode does not print the job itself" "$OUT"
  done
done
printf '%s\n' "$JOB" > "$W/mine"
reset; { echo "$OWN"; cat "$W/mine"; echo "$OWN"; } > "$T"; act Linux --install
check "--install replaces every own line by one" "$(kept_all)/$(grep -c '# fleet-collector-runner$' "$T")/$(said NOTE)/$RC" "kept/1/not said/0"
act Linux --install
check "--install again: still one" "$(kept_all)/$(grep -c '# fleet-collector-runner$' "$T")/$RC" kept/1/0
act Linux --uninstall
check "--uninstall removes what --install wrote" "$(cmp -s "$T" "$W/mine" && echo same)/$RC" same/0
reset; cp "$W/mine" "$T"; act Linux --uninstall
check "--uninstall without an own line: nothing written" "$(wrote)/$RC" no/0
reset; act Linux --uninstall
check "--uninstall without a crontab: nothing written" "$(wrote)/$RC" no/0
reset; act Linux --install
check "--install without a crontab: the runner line is all there is" "$(grep -c . "$T")/$RC" 1/0
mkdir -p "$W/home/a b"; cp "$SRC" "$W/home/a b/collector-runner.sh"
reset; cp "$W/mine" "$T"; act Linux --install "$W/home/a b/collector-runner.sh"
check "--install from a path cron cannot run: refused, nothing written" "$(wrote)/$(failed)/$(said 'cron cannot run')" no/fails/said

echo ""; echo "other lines stay byte for byte"
printf '%s\n# caf\351 \377\n0 2 * * * job \\\\\n\n\n' "$JOB" > "$W/mine"
for l in C C.UTF-8; do
  export LC_ALL=$l
  reset; { echo "$OWN"; cat "$W/mine"; } > "$T"; act Linux --install
  check "--install, $l" "$(kept_all)/$RC" kept/0
  reset; { echo "$OWN"; cat "$W/mine"; } > "$T"; act Linux --uninstall
  check "--uninstall, $l" "$(kept_all)/$RC" kept/0
  reset; { echo "$SHORT"; cat "$W/mine"; } > "$T"; ln -s "$T" "$W/tabs/$(id -un)"; act Darwin --install
  check "macOS short-link clean-up, $l" "$(kept_all)/$(wrote)/$RC" kept/yes/0
  unset LC_ALL
done

printf '%s\n' "$JOB" '# a comment' '10 1 * * * /home/u/second.sh' '20 1 * * * /home/u/third.sh' > "$W/mine"
{ echo "$OWN"; echo "$SHORT"; cat "$W/mine"; } > "$W/start"
size="$(wc -c < "$W/start" | tr -d ' ')"

echo ""; echo "macOS: a listing that was cut short (#186)"
# Cut after every line, in the middle of every line, and at 0 bytes.
cuts=(0); at=0
while IFS= read -r line; do cuts+=($((at + ${#line} / 2))); at=$((at + ${#line} + 1)); cuts+=("$at"); done < "$W/start"
for file in unreadable readable; do
  n=0; lost=""
  for c in "${cuts[@]}"; do
    [ "$c" -lt "$size" ] || continue
    reset; cp "$W/start" "$T"; echo "$c" > "$W/cut"
    [ $file = readable ] && ln -s "$T" "$W/tabs/$(id -un)"
    act Darwin --install; n=$((n+1))
    cmp -s "$T" "$W/start" && [ "$(wrote)" = no ] || lost="$lost $c"
    # The short-link line was in the cut listing: that has to fail, loudly.
    [ "$c" -lt $(( ${#OWN} + ${#SHORT} + 2 )) ] || [ "$(failed)/$(said 'STILL scheduled')/$(said 'crontab -e')" = fails/said/said ] || lost="$lost $c:silent"
  done
  check "cut at $n places, every listing the same, crontab file $file: nothing written" "$n$lost" "12"
done
reset; cp "$W/start" "$T"; act Darwin --install
check "full listing, but no proof: nothing written, says to do it by hand" \
  "$(wrote)/$(failed)/$(said 'Delete that line by hand')/$(said 'Full Disk Access')" "no/fails/said/not said"
# The real file starts with three comment lines that crontab -l leaves out.
reset; cp "$W/start" "$T"; { printf '# DO NOT EDIT\n# (- installed on)\n# (Cron version)\n'; cat "$W/start"; } > "$W/tabs/$(id -un)"
act Darwin --install
check "full listing, proven by the file: only the short-link line goes" \
  "$(cmp -s "$T" <(grep -vxF "$SHORT" "$W/start") && echo exact)/$RC" exact/0
reset; cp "$W/mine" "$T"; act Darwin --install
check "nothing to remove: nothing written, succeeds" "$(wrote)/$RC" no/0

echo ""; echo "Linux: a listing that was cut short"
for mode in --install --uninstall; do
  lost=""; n=0; at=0
  while IFS= read -r line; do
    for k in 1 2 3; do # one of the three listings before the write ends after this line
      reset; cp "$W/start" "$T"; echo "$at" > "$W/cut-$k"; act Linux $mode; n=$((n+1))
      cmp -s "$T" "$W/start" && [ "$(wrote)" = no ] || lost="$lost $k@$at"
    done
    at=$((at + ${#line} + 1))
  done < "$W/start"
  # --uninstall finds no own line when its first listing is empty, and stops there.
  check "$mode: one of the listings is short, $n ways: nothing written" "$n$lost" 18
  lost=""
  for c in $((size - 1)) $((size - 20)); do
    reset; cp "$W/start" "$T"; echo "$c" > "$W/cut"; act Linux $mode
    cmp -s "$T" "$W/start" && [ "$(wrote)/$(failed)" = no/fails ] || lost="$lost $c"
  done
  check "$mode: every listing ends inside a line: nothing written, fails" "$lost" ""
done

echo ""; echo "an edit while the runner works (#187)"
cp "$W/mine" "$W/old-mine"
{ cat "$W/old-mine"; echo "$NEW"; } > "$W/mine"
{ cat "$W/start"; echo "$NEW"; } > "$W/edited"
# By hand: `crontab -e` is open from the start and saves just before call k, or after
# the runner is done. Calls: 3 listings, the write (4), the read back, the clean-up.
for who in "4242 crontab -e" "4242 /usr/bin/crontab -u root -e" "4242 crontab -"; do
  for mode in --install --uninstall; do
    lost=""
    for k in 1 2 3 4 5 6; do
      reset; cp "$W/start" "$T"; echo "$who" > "$W/session"
      echo 'cp "$W/edited" "$T"; rm -f "$W/session"' > "$W/before-$k"
      act Linux $mode
      [ -f "$W/session" ] && . "$W/before-$k"
      grep -qxF "$NEW" "$T" && grep -qxF "$JOB" "$T" || lost="$lost $k"
      # Saved before the first listing is simply the current crontab; else refuse.
      [ "$k" -eq 1 ] || [ "$(wrote)/$(failed)" = no/fails ] || lost="$lost $k:wrote"
    done
    check "$mode, '${who#* }' saves at any of 6 points: kept" "$lost" ""
  done
done
reset; cp "$W/start" "$T"; echo "4242 crontab -e" > "$W/session"; act Linux --install
check "an open editor is named by its process" "$(wrote)/$(failed)/$(said '(process 4242)')" no/fails/said
reset; cp "$W/start" "$T"; touch "$W/ps-fails"; act Linux --install
check "ps fails: nothing written, fails" "$(wrote)/$(failed)/$(said 'cannot list processes')" no/fails/said
# A program that is never seen running. Just before the write (call 4) nothing can
# notice it, which the script says; everywhere else it must be noticed.
for mode in --install --uninstall; do
  lost=""
  for k in 1 2 3 5; do
    reset; cp "$W/start" "$T"; echo 'cp "$W/edited" "$T"' > "$W/before-$k"; act Linux $mode
    grep -qxF "$NEW" "$T" && grep -qxF "$JOB" "$T" || lost="$lost $k"
    [ "$k" -eq 1 ] || [ "$(failed)" = fails ] || lost="$lost $k:success"
    [ "$k" -ne 5 ] || [ "$(said 'does not read back')/$(said 'installed cron')/$(said 'removed cron')" = "said/not said/not said" ] || lost="$lost $k:claims"
  done
  check "$mode, a program writes between two steps: kept, and never called success" "$lost" ""
done
cp "$W/old-mine" "$W/mine"
lost=""
for i in 1 2 3 4 5 6; do
  reset; { echo "$OWN"; cat "$W/mine"; } > "$T"
  run Linux --install >/dev/null & run Linux --install >/dev/null & run Linux --uninstall >/dev/null & wait
  [ "$(kept_all)" = kept ] && [ "$(grep -c '# fleet-collector-runner$' "$T")" -le 1 ] || lost="$lost $i"
done
check "two installs and an uninstall at once, 6 times: other jobs kept, no double runner" "$lost" ""

echo ""; echo "failures are failures"
for mode in --install --uninstall; do
  reset; cp "$W/start" "$T"; touch "$W/deny-read"; act Linux $mode
  check "$mode, crontab unreadable: nothing written, fails" "$(wrote)/$(failed)/$(cmp -s "$T" "$W/start" && echo same)" no/fails/same
  reset; cp "$W/start" "$T"; touch "$W/deny-write"; act Linux $mode
  check "$mode, write refused: fails" "$(failed)/$(said 'did not accept')/$(cmp -s "$T" "$W/start" && echo same)" fails/said/same
  reset; cp "$W/start" "$T"; touch "$W/lose-write"; act Linux $mode
  check "$mode, write exits 0 but did nothing: fails" "$(failed)/$(said 'does not read back')" fails/said
done

echo ""
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
