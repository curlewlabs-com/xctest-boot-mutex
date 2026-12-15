#!/bin/sh
# Tests for bin/xctest-with-launch-retry.sh's retry loop, run through the
# executable, the real boot mutex and a real lock. A fake xcodebuild stands in
# for the real one: per attempt it is denied the launch, fails a test, or
# passes, as each case scripts it, and it refuses an existing result bundle as
# xcodebuild does.
#
# The properties, and the failure each one guards:
#   1. A denial that clears is retried until a pass, and the run is green. The
#      retry is the point; without it the denial is a red that means nothing.
#   2. A denial that persists stops at the retry budget and keeps the exit
#      status and the last attempt's result bundle. An unbounded loop holds
#      the job until its timeout, and a deleted bundle loses the only record
#      of the failure.
#   3. Between attempts the previous bundle is cleared. Left in place, the next
#      attempt dies on "Existing file at -resultBundlePath" before it can
#      launch, and the retry never gets a real second try.
#   4. A real test failure is not retried. A retry there would re-run a
#      regression until it happened to pass.
#   5. Only the final attempt's record is published. A record a retried attempt
#      left would otherwise be read as the run's, though another attempt
#      supplied the exit status.
#   6. Each attempt's record path is private and gone when the wrapper exits,
#      and a caller without the option gets the xcodebuild command it had.
#   7. Anything already at the output path is refused, never written into or
#      replaced: a result bundle or the launch-events file named at the same
#      path would otherwise gain the record or lose its own contents.
#   8. An empty record is no record. An action that opened the file and then
#      failed must not leave the caller something that looks like a receipt.

set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/bin/xctest-with-launch-retry.sh"

TEST_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/xctest-launch-retry-loop-test.XXXXXX")
SUITE_COMPLETE=0
trap 'rm -rf "$TEST_TMPDIR" || echo "WARN: cleanup failed (test result unaffected): $TEST_TMPDIR" >&2; [ "$SUITE_COMPLETE" = 1 ] || exit 1' EXIT

# The lock lives in TMPDIR, so pointing TMPDIR here moves it. The retries and
# their backoff are the wrapper's own, so the persisting case below waits out
# the full budget.
TMPDIR="$TEST_TMPDIR"
RUNNER_TEMP="$TEST_TMPDIR"
export TMPDIR RUNNER_TEMP
# Each case sets the option itself, so one inherited from the caller cannot
# change what a case means.
unset XCTEST_LAUNCH_ATTEMPT_RECORD_OUTPUT

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); }
fail() {
    FAIL=$((FAIL + 1))
    echo "FAIL: $*" >&2
}

check_eq() {
    if [ "$2" = "$3" ]; then
        pass
    else
        fail "$1: expected '$2', got '$3'"
    fi
}

# The fake reads FAKE_PLAN, one word per attempt (deny, dvt, fail or pass; the last
# word repeats), and counts its attempts in FAKE_COUNT. A word ending in +rec
# writes the attempt's number to the record path the wrapper passed, as a
# scheme post-action would; one ending in +empty leaves that file empty. Each attempt appends its arguments to FAKE_ARGS,
# one per line, so a path with spaces stays one argument.
FAKE="$TEST_TMPDIR/fake-xcodebuild"
cat >"$FAKE" <<'FAKE'
#!/bin/sh
count=$(($(cat "$FAKE_COUNT" 2>/dev/null || echo 0) + 1))
echo "$count" >"$FAKE_COUNT"
attempt=$count
bundle=""
record=""
previous=""
for arg in "$@"; do
    [ "$previous" != "-resultBundlePath" ] || bundle=$arg
    case "$arg" in
    XCTEST_LAUNCH_ATTEMPT_RECORD=*) record=${arg#XCTEST_LAUNCH_ATTEMPT_RECORD=} ;;
    esac
    previous=$arg
done
printf '%s\n' "$@" >>"$FAKE_ARGS"
if [ -n "$bundle" ] && [ -e "$bundle" ]; then
    echo "Existing file at -resultBundlePath \"$bundle\""
    exit 64
fi
[ -z "$bundle" ] || mkdir -p "$bundle"
# shellcheck disable=SC2086 # The plan is a word list.
set -- $FAKE_PLAN
step=$1
while [ "$count" -gt 1 ] && [ "$#" -gt 1 ]; do
    shift
    step=$1
    count=$((count - 1))
done
echo "Testing started"
case "$step" in
*+rec)
    [ -z "$record" ] || echo "attempt $attempt" >"$record"
    step=${step%+rec}
    ;;
*+empty)
    [ -z "$record" ] || : >"$record"
    step=${step%+empty}
    ;;
esac
case "$step" in
deny)
    echo "denied by service delegate (SBMainWorkspace) for reason: Busy (\"Application failed preflight checks\")"
    echo "** TEST EXECUTE FAILED **"
    exit 65
    ;;
dvt)
    echo "DVTAssertions: ASSERTION FAILURE in DVTiOSFrameworks/IDEiOSSupportCore/DVTiPhoneSimulator.m:1"
    echo "Details:  (launchSession) should not be nil."
    echo "Method:   -installApplicationWithLaunchSession:error:"
    exit 134
    ;;
fail)
    echo "Test suite 'ATests' started on 'Clone 1 of iPhone'"
    echo "Test case 'ATests.testB()' failed on 'Clone 1 of iPhone' (0.1 seconds)"
    echo "** TEST FAILED **"
    exit 65
    ;;
*)
    echo "Test suite 'ATests' started on 'Clone 1 of iPhone'"
    echo "Test case 'ATests.testB()' passed on 'Clone 1 of iPhone' (0.1 seconds)"
    exit 0
    ;;
esac
FAKE
chmod +x "$FAKE"

# Run the wrapper once; prints "<exit status> <attempts>". With a third
# argument, the wrapper publishes attempt records to that path.
run_case() {
    if [ "$#" -gt 2 ]; then
        XCTEST_LAUNCH_ATTEMPT_RECORD_OUTPUT=$3
        export XCTEST_LAUNCH_ATTEMPT_RECORD_OUTPUT
    else
        unset XCTEST_LAUNCH_ATTEMPT_RECORD_OUTPUT
    fi
    FAKE_PLAN=$1
    FAKE_COUNT="$TEST_TMPDIR/count-$2"
    FAKE_ARGS="$TEST_TMPDIR/args-$2"
    export FAKE_PLAN FAKE_COUNT FAKE_ARGS
    _rc=0
    "$SCRIPT" "$FAKE" test -resultBundlePath "$TEST_TMPDIR/$2.xcresult" \
        >"$TEST_TMPDIR/$2.out" 2>&1 || _rc=$?
    echo "$_rc $(cat "$FAKE_COUNT")"
}

# 1 + 3 + 5. Two denials, then a pass: the cleared bundle lets each retry
# launch, and the passing attempt's record is the one published.
check_eq "denial that clears" "0 3" \
    "$(run_case "deny+rec deny+rec pass+rec" clears "$TEST_TMPDIR/clears.record")"
check_eq "the passing attempt's record" "attempt 3" \
    "$(cat "$TEST_TMPDIR/clears.record" 2>/dev/null)"

# 2 + 5. Denied every time: the first attempt and its four retries, then the
# real status, the last attempt's result bundle and the last attempt's record.
check_eq "denial that persists" "65 5" \
    "$(run_case "deny+rec" persists "$TEST_TMPDIR/persists.record")"
if [ -d "$TEST_TMPDIR/persists.xcresult" ]; then
    pass
else
    fail "the last attempt's result bundle was deleted"
fi
check_eq "the exhausted attempt's record" "attempt 5" \
    "$(cat "$TEST_TMPDIR/persists.record" 2>/dev/null)"

# 4 + 6. A failing test, without the option: one attempt, its own status, and
# no record path in the command.
check_eq "real test failure" "65 1" "$(run_case "fail" real)"
if grep -q '^XCTEST_LAUNCH_ATTEMPT_RECORD=' "$TEST_TMPDIR/args-real"; then
    fail "an attempt was handed a record path without the option"
else
    pass
fi

# 5. A denied attempt leaves a record and the final attempt, which passes,
# leaves none: nothing is published.
check_eq "stale record, final pass" "0 2" \
    "$(run_case "deny+rec pass" stale "$TEST_TMPDIR/stale.record")"
if [ -e "$TEST_TMPDIR/stale.record" ]; then
    fail "a retried attempt's record was published: $(cat "$TEST_TMPDIR/stale.record")"
else
    pass
fi

# 5. A single attempt that fails, with no retry: its own record is published
# and the wrapper returns its status.
check_eq "final record, no retry" "65 1" \
    "$(run_case "fail+rec" final "$TEST_TMPDIR/final.record")"
check_eq "the published record" "attempt 1" \
    "$(cat "$TEST_TMPDIR/final.record" 2>/dev/null)"

# 6. In the retried run above, every attempt was handed its own path outside
# the output, and the wrapper removed them.
sed -n 's/^XCTEST_LAUNCH_ATTEMPT_RECORD=//p' "$TEST_TMPDIR/args-clears" \
    >"$TEST_TMPDIR/paths-clears"
check_eq "a record path per attempt" "3" \
    "$(sort -u "$TEST_TMPDIR/paths-clears" | grep -c .)"
if grep -qxF "$TEST_TMPDIR/clears.record" "$TEST_TMPDIR/paths-clears"; then
    fail "an attempt was handed the output path itself"
else
    pass
fi
while IFS= read -r path; do
    if [ -e "$path" ] || [ -e "$(dirname "$path")" ]; then
        fail "a private record path outlived the wrapper: $path"
    else
        pass
    fi
done <"$TEST_TMPDIR/paths-clears"

# 7. The output path is the result bundle's, so a directory is there when the
# record is published: refused with a warning, and the status kept.
check_eq "directory at the output" "0 1" \
    "$(run_case "pass+rec" collide "$TEST_TMPDIR/collide.xcresult")"
if [ -e "$TEST_TMPDIR/collide.xcresult/1" ]; then
    fail "the record was moved into the directory at the output path"
else
    pass
fi
if grep -q "already exists" "$TEST_TMPDIR/collide.out"; then
    pass
else
    fail "no warning that the output path was occupied"
fi

# 7. The output path is also the launch-events file, which the denial wrote
# before the passing attempt's record is published: the event log survives.
XCTEST_LAUNCH_EVENTS_FILE="$TEST_TMPDIR/shared.path"
export XCTEST_LAUNCH_EVENTS_FILE
check_eq "events file at the output" "0 2" \
    "$(run_case "deny+rec pass+rec" shared "$TEST_TMPDIR/shared.path")"
unset XCTEST_LAUNCH_EVENTS_FILE
check_eq "the event log kept" \
    'springboard-launch-denial:Busy ("Application failed preflight checks")' \
    "$(cat "$TEST_TMPDIR/shared.path" 2>/dev/null)"

# 7. The same, on the failure branch that writes its event after the attempt:
# an Xcode launch-session abort. The record is not appended to the events.
XCTEST_LAUNCH_EVENTS_FILE="$TEST_TMPDIR/abort.path"
export XCTEST_LAUNCH_EVENTS_FILE
check_eq "events file at the output, abort" "134 1" \
    "$(run_case "dvt+rec" abort "$TEST_TMPDIR/abort.path")"
unset XCTEST_LAUNCH_EVENTS_FILE
check_eq "the abort's event log kept" "dvt-launch-session-abort" \
    "$(cat "$TEST_TMPDIR/abort.path" 2>/dev/null)"

# 8. A single attempt that leaves an empty record: nothing is published.
check_eq "empty record" "65 1" \
    "$(run_case "fail+empty" empty "$TEST_TMPDIR/empty.record")"
if [ -e "$TEST_TMPDIR/empty.record" ]; then
    fail "an empty record was published"
else
    pass
fi

echo ""
if [ "$FAIL" -gt 0 ]; then
    echo "FAIL - $FAIL assertions failed, $PASS passed" >&2
    for out in "$TEST_TMPDIR"/*.out; do
        echo "--- $out" >&2
        cat "$out" >&2
    done
    exit 1
fi
echo "OK - $PASS assertions passed"
SUITE_COMPLETE=1
