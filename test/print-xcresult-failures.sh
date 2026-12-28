#!/bin/sh
# Tests for bin/print-xcresult-failures.sh's per-test list of every failure.
#
# The summary xcresulttool reports holds only the first failure of each failed
# test, so a test that failed several assertions showed one of them, which need
# not be the one that explains the failure. These cases guard that every
# recorded assertion is printed, that two test targets sharing a class and
# method name each print under their own identifier, and that a test tree the
# printer cannot read is said to be unread rather than left out silently.
#
# xcrun is a stand-in on PATH that answers from fixture JSON shaped like
# xcresulttool's own output; jq is the real one the printer uses.
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/bin/print-xcresult-failures.sh"

if ! command -v jq >/dev/null 2>&1; then
    echo "ERROR: jq is required to run this suite" >&2
    exit 1
fi

TEST_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/print-xcresult-failures-test.XXXXXX")
SUITE_COMPLETE=0
trap 'rm -rf "$TEST_TMPDIR" || echo "WARN: cleanup failed (test result unaffected): $TEST_TMPDIR" >&2; [ "$SUITE_COMPLETE" = 1 ] || exit 1' EXIT

mkdir "$TEST_TMPDIR/bin" "$TEST_TMPDIR/Results.xcresult" "$TEST_TMPDIR/fixtures"
BUNDLE="$TEST_TMPDIR/Results.xcresult"
FIXTURES="$TEST_TMPDIR/fixtures"
export FIXTURES

# A missing fixture file is a failed read, as xcresulttool fails on a section
# its bundle does not hold.
cat >"$TEST_TMPDIR/bin/xcrun" <<'EOF'
#!/bin/sh
case "$*" in
*"test-results summary"*) cat "$FIXTURES/summary.json" ;;
*"test-results tests"*) cat "$FIXTURES/tests.json" ;;
*) exit 1 ;;
esac
EOF
chmod +x "$TEST_TMPDIR/bin/xcrun"
PATH="$TEST_TMPDIR/bin:$PATH"
export PATH

# The summary names the shared identifier once per target, each with only its
# first failure.
cat >"$FIXTURES/summary.json" <<'EOF'
{"testFailures": [
  {"testIdentifierString": "LoginTests/testRejectsExpiredToken()",
   "failureText": "XCTAssertEqual failed: (\"200\") is not equal to (\"401\")"},
  {"testIdentifierString": "LoginTests/testRejectsExpiredToken()",
   "failureText": "XCTAssertTrue failed - widget token"}
]}
EOF

PASSED=0
FAILED=0

expect() {
    label=$1
    output=$2
    shift 2
    for line in "$@"; do
        if printf '%s\n' "$output" | grep -qxF -- "$line"; then
            PASSED=$((PASSED + 1))
        else
            echo "FAIL: $label: missing line '$line'"
            echo "$output" | sed 's/^/    | /'
            FAILED=$((FAILED + 1))
        fi
    done
}

refuse() {
    label=$1
    output=$2
    text=$3
    if printf '%s\n' "$output" | grep -qF -- "$text"; then
        echo "FAIL: $label: unexpected '$text'"
        echo "$output" | sed 's/^/    | /'
        FAILED=$((FAILED + 1))
    else
        PASSED=$((PASSED + 1))
    fi
}

# Two targets hold a LoginTests/testRejectsExpiredToken(); the app's copy
# recorded two assertions. Each target's test is headed by its own
# nodeIdentifierURL, and a test that passed is not listed.
cat >"$FIXTURES/tests.json" <<'EOF'
{"testNodes": [{"nodeType": "Test Plan", "name": "App", "result": "Failed", "children": [
  {"nodeType": "Unit test bundle", "name": "AppTests", "result": "Failed", "children": [
    {"nodeType": "Test Suite", "name": "LoginTests", "result": "Failed", "children": [
      {"nodeType": "Test Case", "name": "testRejectsExpiredToken()",
       "nodeIdentifier": "LoginTests/testRejectsExpiredToken()",
       "nodeIdentifierURL": "test://com.apple.xcode/App/AppTests/LoginTests/testRejectsExpiredToken",
       "result": "Failed", "children": [
        {"nodeType": "Failure Message", "name": "XCTAssertEqual failed: (\"200\") is not equal to (\"401\")"},
        {"nodeType": "Failure Message", "name": "XCTAssertEqual failed: (\"2\") is not equal to (\"1\")"}]},
      {"nodeType": "Test Case", "name": "testAcceptsFreshToken()",
       "nodeIdentifier": "LoginTests/testAcceptsFreshToken()",
       "nodeIdentifierURL": "test://com.apple.xcode/App/AppTests/LoginTests/testAcceptsFreshToken",
       "result": "Passed"}]}]},
  {"nodeType": "Unit test bundle", "name": "WidgetTests", "result": "Failed", "children": [
    {"nodeType": "Test Suite", "name": "LoginTests", "result": "Failed", "children": [
      {"nodeType": "Test Case", "name": "testRejectsExpiredToken()",
       "nodeIdentifier": "LoginTests/testRejectsExpiredToken()",
       "nodeIdentifierURL": "test://com.apple.xcode/App/WidgetTests/LoginTests/testRejectsExpiredToken",
       "result": "Failed", "children": [
        {"nodeType": "Failure Message", "name": "XCTAssertTrue failed - widget token"}]}]}]}]}]}
EOF
out=$(sh "$SCRIPT" "$BUNDLE" 2>&1)
expect "every failure" "$out" \
    "[FAIL] test://com.apple.xcode/App/AppTests/LoginTests/testRejectsExpiredToken" \
    '    XCTAssertEqual failed: ("200") is not equal to ("401")' \
    '    XCTAssertEqual failed: ("2") is not equal to ("1")' \
    "[FAIL] test://com.apple.xcode/App/WidgetTests/LoginTests/testRejectsExpiredToken" \
    "    XCTAssertTrue failed - widget token"
refuse "every failure" "$out" "testAcceptsFreshToken"
refuse "every failure" "$out" "could not read the test tree"
# The summary section is unchanged: it still prints each target's first failure.
expect "summary kept" "$out" \
    "[FAIL] LoginTests/testRejectsExpiredToken()" \
    "    XCTAssertTrue failed - widget token"

# A tree the printer cannot read leaves the summary section as it was and says,
# in the second section's place, that each test shows its first failure only.
rm "$FIXTURES/tests.json"
out=$(sh "$SCRIPT" "$BUNDLE" 2>&1)
expect "unreadable tree" "$out" \
    "[FAIL] LoginTests/testRejectsExpiredToken()" \
    '    XCTAssertEqual failed: ("200") is not equal to ("401")'
if printf '%s\n' "$out" | grep -qF "could not read the test tree - each test above shows its first failure only"; then
    PASSED=$((PASSED + 1))
else
    echo "FAIL: unreadable tree: no note that each test shows its first failure only"
    echo "$out" | sed 's/^/    | /'
    FAILED=$((FAILED + 1))
fi

SUITE_COMPLETE=1
echo ""
echo "print-xcresult-failures: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
