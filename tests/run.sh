#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# scrubjay's test runner. No frameworks, no dependencies beyond bash + jq + coreutils.
#
#   tests/run.sh                 run everything
#   tests/run.sh adapters ship   run only tests/test_adapters.sh and tests/test_ship.sh
#
# Each tests/test_*.sh runs in its own process with its own sandbox ($HOME moved into a temp dir —
# see tests/lib.sh), so tests cannot see each other's state, your ~/.claude, or your NAS. Exit code
# is non-zero if any check failed, which is what CI keys off.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
TESTS_DIR="tests"

command -v jq >/dev/null 2>&1 || { echo "tests: jq is required"; exit 1; }

# Which files to run: everything, or just the names given.
files=()
if [ $# -eq 0 ]; then
  for f in "$TESTS_DIR"/test_*.sh; do [ -f "$f" ] && files+=("$f"); done
else
  for name in "$@"; do
    f="$TESTS_DIR/test_${name#test_}.sh"; f="${f%.sh}.sh"
    [ -f "$f" ] || { echo "tests: no such test '$name' ($f)"; exit 1; }
    files+=("$f")
  done
fi
[ "${#files[@]}" -gt 0 ] || { echo "tests: nothing to run"; exit 1; }

pass=0; fail=0; skip=0; failed_files=()

# A file that hangs must fail fast and say which one, not sit until CI's own limit kills the job
# with no log at all. Each file gets SJ_TEST_TIMEOUT seconds (default 300; 0 = no limit), then its
# whole process group is stopped and it counts as failed, by name. Pure bash: `timeout` is GNU-only.
# set -m gives each background job its own process group, so the kill reaches the file's children
# (a stray `sleep`, a server it started) and not this runner. stdin is /dev/null: a test that reads
# it would otherwise wait on whatever the runner was given, which in CI is nothing that ever ends.
TEST_TIMEOUT="${SJ_TEST_TIMEOUT:-300}"
out_f="$(mktemp)" || exit 1
trap 'rm -f "$out_f" "$out_f.timeout"' EXIT
run_file() {  # run_file <file> -> sets rc; the output is in $out_f
  local pid dog=""
  rm -f "$out_f.timeout"
  set -m
  bash "$1" > "$out_f" 2>&1 < /dev/null & pid=$!
  if [ "$TEST_TIMEOUT" -gt 0 ] 2>/dev/null; then
    ( sleep "$TEST_TIMEOUT"; : > "$out_f.timeout"
      kill -TERM -- "-$pid"; sleep 5; kill -KILL -- "-$pid" ) > /dev/null 2>&1 & dog=$!
  fi
  set +m
  wait "$pid"; rc=$?
  kill -- "-$pid" 2>/dev/null   # what the file left running in the background goes with it
  [ -n "$dog" ] && { kill -- "-$dog" 2>/dev/null; wait "$dog" 2>/dev/null; }
  return 0
}

for f in "${files[@]}"; do
  printf '\n\033[1;36m── %s\033[0m\n' "$(basename "$f")"
  t0=$SECONDS
  run_file "$f"; out="$(cat "$out_f")"
  if [ -e "$out_f.timeout" ]; then
    out="$out
  ✗ TIMED OUT: $(basename "$f") still running after ${TEST_TIMEOUT}s (SJ_TEST_TIMEOUT), stopped"
    rc=124
  fi
  # Strip the machine-readable summary line before showing the human output.
  printf '%s\n' "$out" | grep -v '^__RESULT__' || true

  line="$(printf '%s\n' "$out" | grep '^__RESULT__' | tail -1)"
  if [ -n "$line" ]; then
    # shellcheck disable=SC2086  # three integers, deliberately word-split
    set -- $line
    pass=$((pass + $2)); fail=$((fail + $3)); skip=$((skip + $4))
  fi
  if [ "$rc" -ne 0 ]; then
    failed_files+=("$(basename "$f")")
    [ -n "$line" ] && [ "$rc" != 124 ] || fail=$((fail + 1))   # died or hung before it could report
  fi
  printf '  (%ss)\n' "$((SECONDS - t0))"
done

echo
printf '\033[1m─────────────────────────────────────────\033[0m\n'
printf '  \033[32m%d passed\033[0m' "$pass"
[ "$skip" -gt 0 ] && printf '   \033[33m%d skipped\033[0m' "$skip"
[ "$fail" -gt 0 ] && printf '   \033[31m%d FAILED\033[0m' "$fail"
echo
if [ "${#failed_files[@]}" -gt 0 ]; then
  printf '  failing files: %s\n' "${failed_files[*]}"
  exit 1
fi
exit 0
