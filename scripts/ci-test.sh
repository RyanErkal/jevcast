#!/bin/bash
# Runs the two built test modules at the same time, each in one process and in its usual order.
# Build first: swift build --build-tests
# Every test class comes from `swift test list`, and the run fails unless the number of tests
# executed equals the number listed, so a new class cannot be left out.
set -euo pipefail
cd "$(dirname "$0")/.."
# These LauncherCore classes assert short time limits, so they run after the others.
TIMED='^LauncherCoreTests\.(ClipSearchTests|NativeMailSignInLimitTests)$'
WORK="$(mktemp -d "${TMPDIR:-/tmp}/jevcast-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
BUNDLE="$(swift build --show-bin-path)/JevLauncherPackageTests.xctest"
swift test list --skip-build 2>/dev/null | grep -E '^[A-Za-z0-9_]+\.[A-Za-z0-9_]+/' > "$WORK/tests"
TOTAL="$(wc -l < "$WORK/tests" | tr -d ' ')"
cut -d/ -f1 "$WORK/tests" | sort -u > "$WORK/classes"
grep -E "$TIMED" "$WORK/classes" > "$WORK/timed"
grep -vE "$TIMED" "$WORK/classes" | grep '^LauncherCoreTests\.' > "$WORK/core"
grep -v '^LauncherCoreTests\.' "$WORK/classes" > "$WORK/app"
# Each line shows at once with its module's name, so a hung run's log shows the test that hung.
run() {
  local start=$SECONDS status=0
  # A home of its own keeps one module's preferences out of the other.
  mkdir -p "$WORK/home-$1/Library/Preferences"
  CFFIXED_USER_HOME="$WORK/home-$1" xcrun xctest -XCTest "$(paste -sd, "$WORK/$1")" "$BUNDLE" 2>&1 |
    sed -l "s/^/[$1] /" | tee "$WORK/$1.log" || status=$?
  echo "$((SECONDS - start))" > "$WORK/$1.time"
  return $status
}
failed=0
run core & core=$!
run app & app=$!
wait "$core" || failed=1
wait "$app" || failed=1
run timed || failed=1
ran=0
for part in core app timed; do
  count="$(sed -nE 's/.*Executed ([0-9]+) tests?,.*/\1/p' "$WORK/$part.log" | tail -1)"
  echo "$part: ${count:-0} tests in $(cat "$WORK/$part.time")s"
  ran=$((ran + ${count:-0}))
done
grep -hE ' error: |: error:|Fatal error' "$WORK"/*.log || true
echo "Ran $ran of $TOTAL tests."
if [ "$ran" -ne "$TOTAL" ]; then echo "::error::Ran $ran of $TOTAL tests."; failed=1; fi
exit "$failed"
