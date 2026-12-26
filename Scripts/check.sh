#!/bin/bash
# Runs every test, then builds the app and verifies its signature.
#
# The pre-push hook runs this before anything reaches GitHub. Turn the hook on once
# per clone with: git config core.hooksPath .githooks
#
# It leaves dist/ alone; use Scripts/build-app.sh to build an app to run.
set -euo pipefail

cd "$(dirname "$0")/.."

LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT

fail() { echo "✗ $*" >&2; exit 1; }

# Runs a command, showing its output only if it fails.
quietly() { "$@" >"$LOG" 2>&1 || { cat "$LOG" >&2; fail "failed: $*"; }; }

# Says how many tests the last command ran, and fails if it ran none.
count_tests() {
  local n
  n="$(awk '/Test run with [0-9]+ test.* passed/ {for (i = 1; i < NF; i++) if ($i == "with") n += $(i + 1)} END {print n + 0}' "$LOG")"
  [ "$n" -gt 0 ] || { cat "$LOG" >&2; fail "no tests ran"; }
  echo "  $n passed"
}

echo "▸ build the tests"
quietly swift build --build-tests

echo "▸ test"
quietly swift test --skip-build --skip PerformanceRegressionTests
count_tests

echo "▸ speed tests"
# On their own, because the other tests running alongside would slow them down.
quietly swift test --skip-build --filter PerformanceRegressionTests
count_tests

echo "▸ test the optimized code"
# What people run is optimized, and the compiler can break code that works without it.
OPTIMIZED=(-c release -Xswiftc -enable-testing --scratch-path .build/check/tests)
quietly swift build --build-tests "${OPTIMIZED[@]}"
quietly swift test --skip-build "${OPTIMIZED[@]}" --skip PerformanceRegressionTests
count_tests

echo "▸ build the app"
APP=".build/check/Flickrino.app"
# In a build folder of its own: sharing one with the tests makes each rebuild the other.
quietly env APP="$APP" SCRATCH=.build/check/build CONFIG=release Scripts/build-app.sh
quietly codesign --verify --deep --strict "$APP"

echo "✓ all checks passed"
