#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
# bin/sj-shots.sh (sj shots), bin/sj-cloudlink.py (sj link) and hooks/shots-hint.sh: the newest
# screenshots across the configured folders, copied in from another machine when there are none
# here, with Nextcloud addresses; and the prompt hook that hands them to the model.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

SHOTS="$APP/bin/sj-shots.sh"
HOOK="$APP/hooks/shots-hint.sh"
A="$SANDBOX/shots-a"; B="$SANDBOX/shots-b"; mkdir -p "$A" "$B"
touch -t 202601010900 "$A/old.png"
touch -t 202601021000 "$B/newest.jpg"
touch -t 202601011200 "$A/middle.PNG"
touch -t 202601030000 "$A/notes.txt"
export SCRUBJAY_SHOTS="$A:$B"

section "newest first, across folders, images only"
out="$(bash "$SHOTS" 3 --paths)"
assert_eq "newest across both folders, in order" "$B/newest.jpg
$A/middle.PNG
$A/old.png" "$out"
assert_eq "N limits the list" "$B/newest.jpg" "$(bash "$SHOTS" 1 --paths)"
assert_contains "each line carries an age" "$(bash "$SHOTS" 1)" "days ago"
bash "$SHOTS" x >/dev/null 2>&1; assert_eq "a bad argument is usage" 2 "$?"
SCRUBJAY_SHOTS="$SANDBOX/none" bash "$SHOTS" >/dev/null 2>&1; assert_eq "no folder, no remote: exit 1" 1 "$?"
mkdir -p "$SANDBOX/empty"
SCRUBJAY_SHOTS="$SANDBOX/empty" bash "$SHOTS" >/dev/null 2>&1; assert_eq "no screenshot: exit 1" 1 "$?"

section "Nextcloud addresses"
export SCRUBJAY_VIEW_NEXTCLOUD="https://cloud.example" SCRUBJAY_VIEW_NEXTCLOUD_MAP="$SANDBOX=/Files"
if need_cmd python3 "sj link"; then
  assert_contains "a file opens its folder, picked out" "$(bash "$SHOTS" 1)" \
    "https://cloud.example/apps/files/files?dir=/Files/shots-b&scrollto=newest.jpg"
  assert_eq "sj link: a folder opens itself" "https://cloud.example/apps/files/files?dir=/Files/shots-a" \
    "$(python3 "$APP/bin/sj-cloudlink.py" "$A")"
  python3 "$APP/bin/sj-cloudlink.py" /elsewhere >/dev/null; assert_eq "outside the map: exit 1" 1 "$?"
fi
unset SCRUBJAY_VIEW_NEXTCLOUD SCRUBJAY_VIEW_NEXTCLOUD_MAP

section "from another machine"
# A fake ssh that runs the command here: the far side's folder is $B.
mkdir -p "$SANDBOX/fakebin"
cat > "$SANDBOX/fakebin/ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; -n) shift; exec </dev/null ;; *) break ;; esac; done
# Like the real one, without -n it forwards (here: drains) a piped stdin.
shift; [ -p /dev/stdin ] && cat >/dev/null; eval "$*"
SH
chmod +x "$SANDBOX/fakebin/ssh"
out="$(PATH="$SANDBOX/fakebin:$PATH" SCRUBJAY_SHOTS="$SANDBOX/none" SCRUBJAY_SHOTS_REMOTE="far:$B" \
  SCRUBJAY_ASSETS="$SANDBOX/assets" bash "$SHOTS" 1 --paths)"
assert_eq "the newest is copied in" "$SANDBOX/assets/shots/newest.jpg" "$out"
assert_file "and is there to open" "$SANDBOX/assets/shots/newest.jpg"
C="$SANDBOX/shots-c"; mkdir -p "$C"; touch -t 202601040000 "$C/far-newer.png"
out="$(PATH="$SANDBOX/fakebin:$PATH" SCRUBJAY_SHOTS="$A" SCRUBJAY_SHOTS_REMOTE="far:$C" \
  SCRUBJAY_ASSETS="$SANDBOX/assets" bash "$SHOTS" 2 --paths)"
touch -t 202601035900 "$C/far-second.png" 2>/dev/null || touch -t 202601032300 "$C/far-second.png"
out2="$(PATH="$SANDBOX/fakebin:$PATH" SCRUBJAY_SHOTS="$SANDBOX/none" SCRUBJAY_SHOTS_REMOTE="far:$C" \
  SCRUBJAY_ASSETS="$SANDBOX/assets" bash "$SHOTS" 2 --paths)"
assert_eq "every remote one is copied, not only the first" 2 "$(printf '%s\n' "$out2" | grep -c .)"
assert_eq "here and there merge, newest first" "$SANDBOX/assets/shots/far-newer.png
$A/middle.PNG" "$out"
if need_cmd python3 "remote link"; then
  out="$(PATH="$SANDBOX/fakebin:$PATH" SCRUBJAY_SHOTS="$SANDBOX/none" SCRUBJAY_SHOTS_REMOTE="far:$C" \
    SCRUBJAY_ASSETS="$SANDBOX/assets" SCRUBJAY_VIEW_NEXTCLOUD="https://cloud.example" \
    SCRUBJAY_VIEW_NEXTCLOUD_MAP="$SANDBOX=/Files" bash "$SHOTS" 1)"
  assert_contains "a copy links to the original's address" "$out" "dir=/Files/shots-c&scrollto=far-newer.png"
fi

section "the prompt hook"
hook() { printf '{"prompt":%s}' "$(jq -Rn --arg p "$1" '$p')" | bash "$HOOK"; }
out="$(hook "I took a screenshot, look")"
assert_contains "a screenshot prompt gets the newest path" "$out" "$B/newest.jpg"
assert_contains "as UserPromptSubmit context" "$(jq -r .hookSpecificOutput.hookEventName <<<"$out")" "UserPromptSubmit"
out="$(SCRUBJAY_VIEW_NEXTCLOUD="https://cloud.example" SCRUBJAY_VIEW_NEXTCLOUD_MAP="$SANDBOX=/Files" hook "screenshot")"
if need_cmd python3 "hook links"; then
  assert_eq "only the newest carries a Nextcloud link" 1 "$(jq -r .hookSpecificOutput.additionalContext <<<"$out" | grep -c 'https://')"
fi
assert_contains "German works too" "$(hook "schau dir das Bildschirmfoto an")" "newest.jpg"
assert_eq "any other prompt: silence" "" "$(hook "fix the build")"
assert_eq "a snippet is not a snip" "" "$(hook "add a code snippet")"
assert_eq "turned off: silence" "" "$(SCRUBJAY_SHOTS_HOOK=0 hook "screenshot")"
assert_contains "none found: says so" "$(SCRUBJAY_SHOTS="$SANDBOX/none" hook "screenshot")" "No screenshot found"

finish
