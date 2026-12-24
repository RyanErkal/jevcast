#!/bin/bash
# Runs the built tests in several processes at once. Build first: swift build --build-tests
#   LANES  how many processes share the ordinary tests. The default is 3, one for each core of a hosted Mac.
# Every test class comes from `swift test list`, and the run fails unless the number of tests
# executed equals the number listed, so a new class cannot be left out.
set -euo pipefail
cd "$(dirname "$0")/.."
LANES="${LANES:-3}"
# These assert millisecond limits or wait fixed times, and failed on a busy Mac, so they run alone
# after the others.
TIMED="ClipSearchTests MailLabelTests MailPagingTests NativeMailReaderTests LauncherPerformanceTests DictationPillTests MailReaderScrollTests \
MailDraftImportTests DictationControllerTests LauncherHardeningTests NativeMailSignInLimitTests"
# Seconds on a hosted runner for the classes that mostly wait. Others count 0.08 seconds a test.
SLOW="StagedEngineTests=21 LauncherFlowTests=7 ProcessSupervisorTests=4 ClipboardHistoryTests=4 SearchRegressionTests=4 MailRegressionTests=3 MailReceivedAttachmentsTests=3 PanelScrollTests=3 AutomationHardeningTests=3"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/jevcast-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
BUNDLE="$(swift build --show-bin-path)/JevLauncherPackageTests.xctest"
swift test list --skip-build 2>/dev/null | grep -E '^[A-Za-z0-9_]+\.[A-Za-z0-9_]+/' > "$WORK/tests"
TOTAL="$(wc -l < "$WORK/tests" | tr -d ' ')"
# Longest class first, each to the lane with the least work so far. Lane 0 holds the timed tests.
cut -d/ -f1 "$WORK/tests" | sort | uniq -c | awk -v timed="$TIMED" -v slow="$SLOW" '
  BEGIN { n = split(timed, t, " "); for (i = 1; i <= n; i++) alone[t[i]] = 1
          n = split(slow, s, " "); for (i = 1; i <= n; i++) { split(s[i], p, "="); cost[p[1]] = p[2] } }
  { split($2, c, "."); if (c[2] in alone) print 9999, $2, "timed"
    else print (c[2] in cost ? cost[c[2]] : $1 * 0.08), $2, "shared" }' | sort -k1,1rn -k2,2 |
awk -v lanes="$LANES" -v work="$WORK" '
  $3 == "timed" { lane = 0 }
  $3 == "shared" { lane = 1; for (i = 2; i <= lanes; i++) if (load[i] < load[lane]) lane = i; load[lane] += $1 }
  { list[lane] = list[lane] (list[lane] == "" ? "" : ",") $2 }
  END { for (i in list) print list[i] > (work "/lane" i) }'
run_lane() {
  # A home of its own keeps one lane's preferences out of the others.
  mkdir -p "$WORK/home$1/Library/Preferences"
  local start=$SECONDS status=0
  CFFIXED_USER_HOME="$WORK/home$1" xcrun xctest -XCTest "$(cat "$WORK/lane$1")" "$BUNDLE" > "$WORK/log$1" 2>&1 || status=$?
  echo "$((SECONDS - start))" > "$WORK/time$1"
  return $status
}
failed=0
report() {
  echo "::group::Lane $1 ($(cat "$WORK/time$1")s)"; cat "$WORK/log$1"; echo "::endgroup::"
}
pids=()
for lane in $(seq 1 "$LANES"); do run_lane "$lane" & pids+=("$!"); done
for lane in $(seq 1 "$LANES"); do wait "${pids[$((lane - 1))]}" || failed=1; report "$lane"; done
run_lane 0 || failed=1
report 0
ran=0
for lane in $(seq 0 "$LANES"); do
  count="$(sed -nE 's/.*Executed ([0-9]+) tests?,.*/\1/p' "$WORK/log$lane" | tail -1)"
  echo "Lane $lane: ${count:-0} tests in $(cat "$WORK/time$lane")s"
  ran=$((ran + ${count:-0}))
done
grep -hE ' error: |: error:' "$WORK"/log* || true
if [ "$ran" -ne "$TOTAL" ]; then echo "::error::Ran $ran of $TOTAL tests."; failed=1; fi
echo "Ran $ran of $TOTAL tests."
exit "$failed"
