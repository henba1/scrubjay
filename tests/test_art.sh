#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
# bin/sj-art.py — artefacts in the terminal. Pixels need a terminal to look at, so this checks the
# parts a test can see: text kinds render, a missing tool or file says so, the rest still shows.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

need_cmd python3 "art" || { finish; exit; }
ART="$APP/bin/sj-art.py"
D="$SANDBOX/art"; mkdir -p "$D"
printf 'joint,angle\nJ1,10\nJ2,20\n' > "$D/data.csv"
printf '# Title\n\nsome text\n\n![](pic.png)\n\nafter\n' > "$D/notes.md"
printf 'print("hi")\n' > "$D/x.py"
art() { COLUMNS=80 python3 "$ART" -f symbols "$@" 2>&1; }

section "text kinds"
out="$(art "$D/data.csv")"
assert_contains "csv shows its header"      "$out" "joint"
assert_contains "csv shows its rows"        "$out" "J2"
out="$(art "$D/notes.md")"
assert_contains "markdown shows its heading" "$out" "Title"
assert_contains "markdown keeps text after an image" "$out" "after"
assert_contains "a missing inline image is named" "$out" "pic.png"
assert_contains "code shows" "$(art "$D/x.py")" "hi"

section "failures stay readable"
out="$(art "$D/nope.png" "$D/data.csv")"
assert_contains "a missing file says so"    "$out" "no such file"
assert_contains "and the next file still shows" "$out" "J1"
out="$(PATH=/nonexistent "$(command -v python3)" "$ART" -f symbols "$D/notes.md" 2>&1)"
assert_contains "no tools: still prints the markdown" "$out" "some text"
touch "$D/pic.png"
out="$(PATH=/nonexistent "$(command -v python3)" "$ART" "$D/pic.png" 2>&1)"
assert_contains "no chafa: says what is missing" "$out" "chafa"

finish
