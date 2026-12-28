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

# The lines between a section's title and its closing rule.
section() {
    printf '%s\n' "$2" | awk -v title="-------- $1 --------" '
        $0 == title { inside = 1; next }
        inside && /^-+$/ { exit }
        inside { print }
    '
}

same() {
    label=$1
    actual=$2
    expected=$3
    if [ "$actual" = "$expected" ]; then
        PASSED=$((PASSED + 1))
    else
        echo "FAIL: $label"
        echo "  expected:"
        printf '%s\n' "$expected" | sed 's/^/    | /'
        echo "  actual:"
        printf '%s\n' "$actual" | sed 's/^/    | /'
        FAILED=$((FAILED + 1))
    fi
}

SUMMARY_SECTION='[FAIL] LoginTests/testRejectsExpiredToken()
    XCTAssertEqual failed: ("200") is not equal to ("401")

[FAIL] LoginTests/testRejectsExpiredToken()
    XCTAssertTrue failed - widget token'

# Two targets hold a LoginTests/testRejectsExpiredToken(); the app's copy
# recorded two assertions. Each target's failures are listed under its own
# header, and a test that passed is not listed.
cat >"$FIXTURES/tests.json" <<'JSON'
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
  {"nodeType": "UI test bundle", "name": "WidgetTests", "result": "Failed", "children": [
    {"nodeType": "Test Suite", "name": "LoginTests", "result": "Failed", "children": [
      {"nodeType": "Test Case", "name": "testRejectsExpiredToken()",
       "nodeIdentifier": "LoginTests/testRejectsExpiredToken()",
       "nodeIdentifierURL": "test://com.apple.xcode/App/WidgetTests/LoginTests/testRejectsExpiredToken",
       "result": "Failed", "children": [
        {"nodeType": "Failure Message", "name": "XCTAssertTrue failed - widget token"}]}]}]}]}]}
JSON
out=$(sh "$SCRIPT" "$BUNDLE" 2>&1)
same "summary section is unchanged" "$(section "XCTest assertion failures" "$out")" "$SUMMARY_SECTION"
same "every failure, under each target's URL" "$(section "Every failure, per failed test" "$out")" \
    '[FAIL] test://com.apple.xcode/App/AppTests/LoginTests/testRejectsExpiredToken
    XCTAssertEqual failed: ("200") is not equal to ("401")
    XCTAssertEqual failed: ("2") is not equal to ("1")

[FAIL] test://com.apple.xcode/App/WidgetTests/LoginTests/testRejectsExpiredToken
    XCTAssertTrue failed - widget token'

# The schema leaves nodeIdentifierURL optional. Without it, each header still
# names its target, from the test bundle the case sits in.
jq 'walk(if type == "object" then del(.nodeIdentifierURL) else . end)' \
    "$FIXTURES/tests.json" >"$FIXTURES/no-url.json"
mv "$FIXTURES/no-url.json" "$FIXTURES/tests.json"
out=$(sh "$SCRIPT" "$BUNDLE" 2>&1)
same "every failure, under each target's bundle name" "$(section "Every failure, per failed test" "$out")" \
    '[FAIL] AppTests/LoginTests/testRejectsExpiredToken()
    XCTAssertEqual failed: ("200") is not equal to ("401")
    XCTAssertEqual failed: ("2") is not equal to ("1")

[FAIL] WidgetTests/LoginTests/testRejectsExpiredToken()
    XCTAssertTrue failed - widget token'

# A tree the printer cannot read leaves the summary section as it was and says,
# in the second section's place, that each test shows its first failure only.
rm "$FIXTURES/tests.json"
out=$(sh "$SCRIPT" "$BUNDLE" 2>&1)
same "summary section is unchanged without a tree" "$(section "XCTest assertion failures" "$out")" "$SUMMARY_SECTION"
same "unreadable tree" "$(section "Every failure, per failed test" "$out")" \
    "(could not read the test tree - each test above shows its first failure only; open the bundle in Xcode: $BUNDLE)"

echo ""
echo "print-xcresult-failures: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
SUITE_COMPLETE=1
