#!/bin/bash
# Runs every test, then builds the app and verifies its signature.
#
# The pre-push hook runs this before anything reaches GitHub. Turn the hook on once
# per clone with: git config core.hooksPath .githooks
#
# It leaves dist/ alone; use Scripts/build-app.sh to build an app to run.
set -euo pipefail

cd "$(dirname "$0")/.."

LOGS="$(mktemp -d)"
# Gives each command below a process group, so that all of it can be stopped if this ends early.
set -m
cleanup() {
  local group
  for group in $(jobs -p); do kill -INT -- "-$group" 2>/dev/null || true; done
  rm -rf "$LOGS"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() { echo "✗ $*" >&2; exit 1; }

# Starts a command in the background, keeping its output under a name for `finish`.
start() {
  local name="$1"
  shift
  "$@" >"$LOGS/$name" 2>&1 &
  echo "$!" >"$LOGS/$name.pid"
}

# Waits for the named commands. If any fails, shows the output of each one that did.
finish() {
  local name failed=""
  for name in "$@"; do
    wait "$(cat "$LOGS/$name.pid")" || { cat "$LOGS/$name" >&2; failed="$failed $name"; }
  done
  [ -z "$failed" ] || fail "failed:$failed"
}

# Says how many tests the named command ran, and fails if it ran none.
count_tests() {
  local n
  n="$(awk '/Test run with [0-9]+ test.* passed/ {for (i = 1; i < NF; i++) if ($i == "with") n += $(i + 1)} END {print n + 0}' "$LOGS/$1")"
  [ "$n" -gt 0 ] || { cat "$LOGS/$1" >&2; fail "no tests ran"; }
  echo "  $n $1 passed"
}

# What people run is optimized, and the compiler can break code that works without it.
OPTIMIZED=(-c release -Xswiftc -enable-testing --scratch-path .build/check/tests)
APP=".build/check/Flickrino.app"

echo "▸ build the tests, optimized and not, and the app"
# Each in a build folder of its own: sharing one makes each rebuild the others.
start tests-build swift build --build-tests
start optimized-tests-build swift build --build-tests "${OPTIMIZED[@]}"
start app-build env APP="$APP" SCRATCH=.build/check/build CONFIG=release Scripts/build-app.sh
finish tests-build optimized-tests-build app-build
codesign --verify --deep --strict "$APP" || fail "the app's signature is not valid"

echo "▸ test"
start tests swift test --skip-build --skip PerformanceRegressionTests
start optimized-tests swift test --skip-build "${OPTIMIZED[@]}" --skip PerformanceRegressionTests
finish tests optimized-tests
count_tests tests
count_tests optimized-tests

# On their own, because anything running alongside would slow them down.
start speed-tests swift test --skip-build --filter PerformanceRegressionTests
finish speed-tests
count_tests speed-tests

echo "✓ all checks passed"
