#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# bin/keepers/ — the seam that says where a kept agent lives. What must hold: SCRUBJAY_KEEPER picks
# the file (tmux by default), an unknown keeper is refused with its name; every keeper defines the
# whole contract in bin/keepers/README.md; sj_keeper_place_of finds the place of a process or of its
# nearest ancestor that is a place's root, and nothing for a process outside every place.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
. "$APP/bin/lib.sh"

section "choosing a keeper"
assert_eq "tmux by default" "tmux" "$(unset SCRUBJAY_KEEPER; sj_keeper)"
assert_eq "SCRUBJAY_KEEPER picks it" "other" "$(SCRUBJAY_KEEPER=other sj_keeper)"
out="$(SCRUBJAY_KEEPER=nosuch bash -c '. "$1/bin/lib.sh"; sj_load_keeper' _ "$APP" 2>&1)"; rc=$?
assert_eq "an unknown keeper fails" "1" "$rc"
assert_contains "and names itself" "$out" "unknown keeper 'nosuch'"
out="$(SCRUBJAY_KEEPER=nosuch bash -c '. "$1/bin/lib.sh"; sj_load_keeper 2>/dev/null
  printf "%s|%s|" "$(sjk_places)" "$(sjk_attached %1)"; sjk_has x || echo none' _ "$APP")"
assert_eq "it keeps nothing instead: no places, nobody attached, no group" "|0|none" "$out"

section "every keeper keeps the contract"
fns="$(sed -n 's/^| `\(sjk_[a-z_]*\).*/\1/p' "$APP/bin/keepers/README.md" | sort -u)"
[ -n "$fns" ] && _ok "the README lists the functions" || _no "the README lists the functions" "none found"
for f in "$APP"/bin/keepers/*.sh; do
  k="$(basename "$f" .sh)"
  missing="$(SCRUBJAY_KEEPER="$k" bash -c '. "$1/bin/lib.sh"; sj_load_keeper || exit 1
    for fn in $2; do declare -F "$fn" >/dev/null || echo "$fn"; done' _ "$APP" "$fns")"
  assert_eq "$k defines them all" "" "$missing"
done

section "the place a process runs in"
mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/faketmux" <<'EOF'
#!/usr/bin/env bash
[ "$1" = list-panes ] && cat "$SANDBOX/panes"
EOF
chmod +x "$SANDBOX/stubbin/faketmux"
export PATH="$SANDBOX/stubbin:$PATH" SJ_KEEP_TMUX=faketmux
# a shell whose child sleeps: the pane's root is the shell, the agent its child
bash -c 'sleep 30 & echo $! > "$SANDBOX/child"; wait' & shell=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$SANDBOX/child" ] && break; sleep 0.1; done
child="$(cat "$SANDBOX/child")"
printf '%s\t%%7\tsj-claude-w\t1\n' "$shell" > "$SANDBOX/panes"
assert_eq "the root itself" "$shell	%7	sj-claude-w	1" "$(sj_keeper_place_of "$shell")"
assert_eq "a descendant, through its parent" "$shell	%7	sj-claude-w	1" "$(sj_keeper_place_of "$child")"
sj_keeper_place_of $$ >/dev/null && _no "a process outside every place: nothing" "found one" || _ok "a process outside every place: nothing"
assert_eq "with the places given, no keeper call" "$shell	%7	sj-claude-w	1" \
  "$(SJ_KEEP_TMUX=/nonexistent sj_keeper_place_of "$child" "$(cat "$SANDBOX/panes")")"
kill "$child" "$shell" 2>/dev/null; wait 2>/dev/null

section "tmux words"
assert_eq "attach hint" "tmux attach -t sj-claude-w" "$(sjk_attach_hint sj-claude-w)"
assert_eq "a place that is gone: nobody attached" "0" "$(SJ_KEEP_TMUX=false sjk_attached %99)"

finish
