#!/usr/bin/env bash
# Integration tests for mailctl. Run as root inside the lab WSL distro:
#
#   run.sh SUITE [TEST...]        SUITE = noble | resolute; TEST = file name in t/
#                                 or a prefix of it ("03", "03-ports"); default: all
#
# Environment: JOBS (parallel tests, default 6), TIMEOUT (seconds per test,
# default 1500), KEEP=1 (leave machines of every test running for inspection),
# MAILCTL_SRC (script under test, default ../../mailctl).
#
# Every test file is independent: it boots its own machines (f-<s>-<id>...) and
# its own fake internet. Logs and results: /lab/results/SUITE/.
# Exit code: 0 all passed, 1 at least one failed, 2 usage.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export ROOT=${ROOT:-$(cd "$HERE/../.." && pwd)}
export LAB=${LAB:-/lab}
SUITE=${1:-}; shift || true
case $SUITE in noble|resolute) ;; *) echo "usage: run.sh noble|resolute [TEST...]" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "run.sh: root required" >&2; exit 2; }
[ -e "${MAILCTL_SRC:-$ROOT/mailctl}" ] || { echo "run.sh: ${MAILCTL_SRC:-$ROOT/mailctl} does not exist" >&2; exit 2; }
JOBS=${JOBS:-6}; TIMEOUT=${TIMEOUT:-1500}
OUT=$LAB/results/$SUITE; mkdir -p "$OUT"

tests=()
if [ $# -eq 0 ]; then
  for f in "$HERE"/t/*.sh; do tests+=("$(basename "$f" .sh)"); done
else
  for a; do
    hit=0
    for f in "$HERE"/t/"$a"*.sh; do [ -e "$f" ] && { tests+=("$(basename "$f" .sh)"); hit=1; }; done
    [ $hit = 1 ] || { echo "run.sh: no test matches '$a'" >&2; exit 2; }
  done
fi

run_one() {
  local name=$1 id=${1%%-*} start rc
  local res=$OUT/$name.res logf=$OUT/$name.log
  rm -rf "$res" "$logf" "$OUT/$name.rc" "$OUT/work-$id"
  start=$(date +%s)
  SUITE=$SUITE T_ID=$id T_NAME=$name RES=$res WORK=$OUT/work-$id \
    timeout -k 20 "$TIMEOUT" bash "$HERE/t/$name.sh" > "$logf" 2>&1
  rc=$?
  [ $rc = 124 ] && echo "FAIL timed out after ${TIMEOUT}s" >> "$res"
  if [ "${KEEP:-0}" != 1 ]; then # a killed test cannot clean up after itself
    local d m
    for d in "$LAB"/run/f-"${SUITE:0:1}"-"$id"*; do
      [ -d "$d" ] || continue; m=$(basename "$d")
      bash "$ROOT/tests/lab/inet.sh" down "$m" >/dev/null 2>&1; bash "$ROOT/tests/lab/lab.sh" down "$m" >/dev/null 2>&1
    done
  fi
  echo "$rc $(( $(date +%s) - start ))" > "$OUT/$name.rc"
}

echo "suite $SUITE: ${#tests[@]} tests, $JOBS in parallel, logs in $OUT"
for name in "${tests[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n || true; done
  run_one "$name" &
done
wait

fail=0
echo
printf '%-6s %-28s %6s  %s\n' RESULT TEST TIME CHECKS
for name in "${tests[@]}"; do
  read -r rc secs < "$OUT/$name.rc"
  nok=$(grep -c '^ok ' "$OUT/$name.res" 2>/dev/null); nbad=$(grep -c '^FAIL ' "$OUT/$name.res" 2>/dev/null)
  if [ "$rc" = 0 ] && [ "${nbad:-0}" = 0 ] && [ "${nok:-0}" -gt 0 ]; then
    printf '%-6s %-28s %5ss  %s ok\n' PASS "$name" "$secs" "$nok"
  else
    fail=1
    printf '%-6s %-28s %5ss  %s ok, %s failed (exit %s)\n' FAIL "$name" "$secs" "${nok:-0}" "${nbad:-0}" "$rc"
    grep '^FAIL ' "$OUT/$name.res" 2>/dev/null | sed 's/^FAIL /         - /'
    [ "${nbad:-0}" = 0 ] && echo "         - the test ended without a verdict: see $OUT/$name.log"
  fi
done
echo
[ $fail = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit $fail
