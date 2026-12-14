#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# The session-log line hooks/log-session.sh appends is the whole catalogue — it is what /sjbrowse
# and /sjrecall read, and what rides the data repo to every machine. This proves the enriched line
# (topic + harness + model + turns + size), the model-authored-topic override, and the write-once
# dedupe. The reader half (sjmcp's _LOG regex) is exercised by the manual parser check; here we lock
# the *shape* the reader depends on.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
export SCRUBJAY_NOSHIP=1   # this test is about the log line, not the transcript relay

LOG="$SCRUBJAY_DATA/logs/testhost.log"

# A claude session on disk where the harness expects it, so the hook detects it and reads its meta.
proj="$HOME/.claude/projects/-home-user-widget-api"; mkdir -p "$proj"
sid="11111111-2222-4333-8444-555555555555"
cp "$FIXTURES/claude-session.jsonl" "$proj/$sid.jsonl"
size="$(stat -c%s "$proj/$sid.jsonl")"
payload() { printf '{"session_id":"%s","cwd":"/home/user/widget-api","transcript_path":"%s"}' "$1" "$proj/$1.jsonl"; }

section "automatic SessionEnd: enriched line, first-prompt topic"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid")"
line="$(grep "session=$sid" "$LOG")"
assert_contains "topic falls back to the first real prompt" "$line" \
  '"the retry backoff fires twice per failure — find out why"'
assert_contains "carries harness + model" "$line" "| harness=claude | model=claude-opus-4-8 |"
assert_contains "carries the turn count" "$line" "| turns=5 |"
assert_contains "carries the byte size" "$line" "| size=$size"

section "publish (/sjlog): a model-authored essence overrides the first prompt"
sid2="22222222-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sid2.jsonl"
SCRUBJAY_HARNESS=claude SCRUBJAY_TOPIC="Fixed double-wrapped retry in the HTTP client" \
  bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' "$APP" "$(payload "$sid2")"
line2="$(grep "session=$sid2" "$LOG")"
assert_contains "essence topic wins over the first prompt" "$line2" \
  '"Fixed double-wrapped retry in the HTTP client"'
assert_contains "essence line still carries model" "$line2" "| model=claude-opus-4-8 |"

section "a stray pipe or quote in the topic cannot break the line"
sid3="33333333-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sid3.jsonl"
SCRUBJAY_HARNESS=claude SCRUBJAY_TOPIC='weird | topic "with" pipes' \
  bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' "$APP" "$(payload "$sid3")"
line3="$(grep "session=$sid3" "$LOG")"
# the topic field must contain exactly one opening + closing quote pair and no bare pipe inside it
assert_contains "quotes are stripped, pipe neutralized" "$line3" '"weird / topic with pipes"'
assert_contains "trailing fields survive the sanitize" "$line3" "| harness=claude | model="

section "a session that recorded nothing gets no catalogue row"
# SessionEnd fires for a session that ended without a single user turn (open, /clear or quit
# straight away) and names a transcript_path the harness never wrote. Nothing is shipped for it,
# so a row would advertise an archive entry that does not exist.
sid4="44444444-2222-4333-8444-555555555555"   # named, never written
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid4")"
assert_eq "no row for a transcript that was never written" "0" "$(grep -c "session=$sid4" "$LOG")"

sid5="55555555-2222-4333-8444-555555555555"; : > "$proj/$sid5.jsonl"   # written, zero bytes
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid5")"
assert_eq "no row for an empty transcript" "0" "$(grep -c "session=$sid5" "$LOG")"

section "write-once: re-ending the same session adds no second line"
n_before="$(grep -c "session=$sid" "$LOG")"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid")"
assert_eq "still one line for the session" "$n_before" "$(grep -c "session=$sid" "$LOG")"

section "the row follows the topic: a new row only when it moved"
. "$APP/bin/lib.sh"
rlog="$SANDBOX/row.log"; t="$SANDBOX/grow.jsonl"; rsid="77777777-2222-4333-8444-555555555555"
urec() { jq -cn --arg t "$1" '{type:"user", message:{role:"user", content:[{type:"text", text:$t}]}}'; }
row() { sj_log_row "$rlog" "$rsid" /w "$t" claude testhost "2026-01-01 00:00" "${1:-}" refresh; }
urec "<command-name>/sjtable</command-name>
<command-args>head=10</command-args>" > "$t"
row; assert_eq "first row titled by the lookup" 1 "$(grep -c '"/sjtable head=10"' "$rlog")"
row; assert_eq "same topic: nothing written" 1 "$?"
assert_eq "same topic: still one row" 1 "$(grep -c "session=$rsid" "$rlog")"
urec "fix the nftables syntax error in the firewall config" >> "$t"
row; assert_eq "topic moved: a row is written" 0 "$?"
assert_contains "the new row carries the work" "$(tail -1 "$rlog")" '"fix the nftables syntax error in the firewall config"'
row "Fixed the nftables config"; assert_contains "an essence is marked" "$(tail -1 "$rlog")" "| essence=1"
urec "write a backup script for the postgres database dumps" >> "$t"
row; assert_contains "the fallback never replaces an essence" "$(tail -1 "$rlog")" '"Fixed the nftables config"'
assert_contains "and the essence mark stays" "$(tail -1 "$rlog")" "| essence=1"

section "with a model: billed only for new prose, never downgraded"
rsid="88888888-2222-4333-8444-555555555555"
ncalls() { if [ -f "$SANDBOX/claude.calls" ]; then wc -l < "$SANDBOX/claude.calls" | tr -d ' '; else echo 0; fi; }
stub_claude
urec "<command-name>/sjtable</command-name>" > "$t"
row; assert_eq "no prose: no model call" 0 "$(ncalls)"
urec "fix the nftables syntax error in the firewall config" >> "$t"
row; assert_contains "new prose: the model's title" "$(tail -1 "$rlog")" '"Retry backoff fix" | session='
assert_contains "and the prompt count it titled" "$(tail -1 "$rlog")" "| prompts=1"
row; assert_eq "no new prose: nothing written" 1 "$?"
assert_eq "no new prose: no second call" 1 "$(ncalls)"
urec "write a backup script for the postgres dumps" >> "$t"
STUB_CLAUDE=fail row
assert_contains "a failed call never downgrades a model title" "$(tail -1 "$rlog")" '"Retry backoff fix" | session='
STUB_CLAUDE="Firewall fix + postgres backups" row
assert_contains "new prose, new title: a row is appended" "$(tail -1 "$rlog")" \
  '"Firewall fix + postgres backups" | session='
rsid="99999999-2222-4333-8444-555555555555"
STUB_CLAUDE=fail row
last="$(tail -1 "$rlog")"
assert_contains "a failed first call falls back to the first prompt" "$last" \
  '"fix the nftables syntax error in the firewall config" | session='
case "$last" in *prompts=*) _no "a fallback row has no prompt count, so it is retried" "$last" ;;
  *) _ok "a fallback row has no prompt count, so it is retried" ;; esac
c0="$(ncalls)"; rsid="aaaaaaaa-2222-4333-8444-555555555555"
sj_log_row "$rlog" "$rsid" /w "$t" claude testhost "" ""
assert_eq "a per-turn (non-refresh) row never calls the model" "$c0" "$(ncalls)"

section "SCRUBJAY_AI_TOPIC=0 in the config file reaches the session-end hook"
sidc="cccccccc-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sidc.jsonl"
mkdir -p "$HOME/.config/scrubjay"; echo 'SCRUBJAY_AI_TOPIC=0' > "$HOME/.config/scrubjay/config"
c0="$(ncalls)"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sidc")"
assert_eq "no model call" "$c0" "$(ncalls)"
assert_contains "the first prompt is the topic" "$(grep "session=$sidc" "$LOG")" \
  '"the retry backoff fires twice per failure — find out why"'
rm -f "$HOME/.config/scrubjay/config"
export SCRUBJAY_AI_TOPIC=0

section "the same call writes a summary, kept while nothing new is said"
stub_claude
export SCRUBJAY_RUN_DIR="$SANDBOX/run"
rsid="bbbbbbbb-2222-4333-8444-555555555555"; t="$SANDBOX/sum.jsonl"
urec "fix the nftables syntax error in the firewall config" > "$t"
arec() { jq -cn --arg t "$1" '{type:"assistant", message:{role:"assistant", content:[{type:"text", text:$t}]}}'; }
arec "Fixed: the set was missing a comma. Reload is not tested yet." >> "$t"
STUB_CLAUDE=$'TITLE: **Firewall syntax fix**\nSUMMARY: Fixed a missing comma in the nftables set | reload left untested.' row
last="$(tail -1 "$rlog")"
assert_contains "the title from TITLE:" "$last" '"Firewall syntax fix" | session='
assert_contains "the summary is the last field, made safe for a row" "$last" \
  "| summary=Fixed a missing comma in the nftables set / reload left untested."
assert_contains "the model saw the agent's last reply" "$(cat "$SANDBOX/claude.in")" "Reload is not tested yet."
c0="$(ncalls)"; arec "one more word" >> "$t"
STUB_CLAUDE="TITLE: should not be asked" row
assert_eq "no new prompt: no call" "$c0" "$(ncalls)"
assert_contains "and the summary stays" "$(tail -1 "$rlog")" "| summary=Fixed a missing comma"
row "Firewall fixed by hand"
assert_contains "an essence keeps the summary" "$(tail -1 "$rlog")" "| summary=Fixed a missing comma"
rsid="cccccccc-2222-4333-8444-555555555555"; urec "rename the backup job" > "$t"
STUB_CLAUDE="Backup job rename" row
case "$(tail -1 "$rlog")" in *summary=*) _no "a reply without the format: a title, no summary" "$(tail -1 "$rlog")" ;;
  *) _ok "a reply without the format: a title, no summary" ;; esac
assert_contains "and that title is its first line" "$(tail -1 "$rlog")" '"Backup job rename" | session='
export SCRUBJAY_AI_TOPIC=0

section "a hand-off says where the session came from (resumed_from=)"
rsid="dddddddd-2222-4333-8444-555555555555"; urec "continue the backup work" > "$t"
sj_resume_mark laptop "$rsid" native "$rsid"
row
assert_contains "native: the row names the other machine" "$(tail -1 "$rlog")" "| resumed_from=laptop:$rsid"
assert_no_file "the mark is used up" "$SCRUBJAY_RUN_DIR/resumed/$rsid"
urec "and add a test" >> "$t"; row
assert_contains "later rows keep it" "$(tail -1 "$rlog")" "| resumed_from=laptop:$rsid"
src="ses_0123456789abcdefGHIJKL"; rsid="eeeeeeee-2222-4333-8444-555555555555"; urec "go on from the opencode chat" > "$t"
sj_resume_mark laptop "$src" context claude /w
other="ffffffff-2222-4333-8444-555555555555"
sj_log_row "$rlog" "$other" /elsewhere "$t" claude testhost "2026-01-01 00:00" "" refresh
case "$(tail -1 "$rlog")" in *resumed_from=*) _no "another folder does not claim a carry-over" "$(tail -1 "$rlog")" ;;
  *) _ok "another folder does not claim a carry-over" ;; esac
row
assert_contains "carry-over: the new session in that folder names its source" "$(tail -1 "$rlog")" "| resumed_from=laptop:$src"
rsid="99999999-3333-4333-8444-555555555555"; urec "unrelated later work" > "$t"; row
case "$(tail -1 "$rlog")" in *resumed_from=*) _no "a carry-over is claimed once" "$(tail -1 "$rlog")" ;;
  *) _ok "a carry-over is claimed once" ;; esac

section "the model's own child session fires no scrubjay hook"
sid7="77777777-3333-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sid7.jsonl"
SCRUBJAY_NO_HOOKS=1 SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid7")"
assert_eq "SessionEnd under SCRUBJAY_NO_HOOKS writes no row" 0 "$(grep -c "session=$sid7" "$LOG")"

section "a session that ends in a subdirectory is catalogued under where it started"
# The payload's cwd is the LIVE one. The row (and everything else the hook files) must use the
# session's origin, or the first SessionEnd after a `cd` would catalogue it under the wrong project.
sid6="66666666-2222-4333-8444-555555555555"
cp "$FIXTURES/claude-session.jsonl" "$proj/$sid6.jsonl"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(printf '{"session_id":"%s","cwd":"/home/user/widget-api/frontend","transcript_path":"%s"}' \
            "$sid6" "$proj/$sid6.jsonl")"
line="$(grep "session=$sid6" "$LOG")"
assert_contains "the row carries the origin cwd" "$line" "| /home/user/widget-api |"

section "a branched session records its parent; nothing else does"
# /branch stamps every copied record with forkedFrom.sessionId. A plain, resumed (same file) or
# /compact-ed (logicalParentUuid, same session) transcript carries no such field.
sid7="77777777-2222-4333-8444-555555555555"
cp "$FIXTURES/claude-branched.jsonl" "$proj/$sid7.jsonl"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid7")"
line="$(grep "session=$sid7" "$LOG")"
assert_contains "fork carries forked_from" "$line" "| forked_from=$sid"
assert_eq "plain session has no forked_from" "0" "$(grep "session=$sid " "$LOG" | grep -c forked_from)"
sid8="88888888-2222-4333-8444-555555555555"
{ cat "$FIXTURES/claude-session.jsonl"
  printf '{"parentUuid":null,"logicalParentUuid":"aaaaaaaa-0000-4000-8000-000000000002","uuid":"cccccccc-0000-4000-8000-000000000001","sessionId":"%s","type":"system","subtype":"compact_boundary","cwd":"/home/user/widget-api"}\n' "$sid8"
} > "$proj/$sid8.jsonl"
SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' \
  "$APP" "$(payload "$sid8")"
assert_eq "compacted session has no forked_from" "0" "$(grep "session=$sid8" "$LOG" | grep -c forked_from)"

"$APP/bin/sj-catalogue.sh" --no-pull >/dev/null 2>&1
assert_contains "catalogue marks the fork" "$(grep "${sid7:0:8}" "$SCRUBJAY_DATA/logs/CATALOGUE.md")" "⑂${sid:0:8} "

section "per turn (Stop): the first turn writes the row, later turns leave it be"
# Stop fires at the end of every turn; the session must be catalogued (and relayed) from the first.
export SCRUBJAY_TURN_SETTLE=0
sidt="a1a1a1a1-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sidt.jsonl"
stop() { printf '{"session_id":"%s","cwd":"/home/user/widget-api","transcript_path":"%s","hook_event_name":"%s"}' \
  "$1" "$proj/$1.jsonl" "$2"; }
run_hook() { SCRUBJAY_HARNESS=claude bash -c 'printf "%s" "$1" | bash "$0/hooks/log-session.sh" --detached' "$APP" "$1"; }
run_hook "$(stop "$sidt" Stop)"
assert_eq "the first turn writes one row" "1" "$(grep -c "session=$sidt" "$LOG")"
first="$(grep "session=$sidt" "$LOG")"
# The session goes on. Read the last line first, then append it: `tail f >> f` reads the file it is
# writing, and uutils tail (Ubuntu 26.04's default) follows the file as it grows — past 4 KiB it never
# finds the end, and filled the CI runner's disk until the runner died.
printf '%s\n' "$(tail -n 1 "$proj/$sidt.jsonl")" >> "$proj/$sidt.jsonl"
run_hook "$(stop "$sidt" Stop)"
assert_eq "a later turn adds none" "1" "$(grep -c "session=$sidt" "$LOG")"

section "session end refreshes the row a turn wrote: appended, last row wins"
run_hook "$(stop "$sidt" SessionEnd)"
assert_eq "one superseding row" "2" "$(grep -c "session=$sidt" "$LOG")"
last="$(grep "session=$sidt" "$LOG" | tail -n 1)"
assert_contains "it carries the grown size" "$last" "| size=$(wc -c < "$proj/$sidt.jsonl" | tr -d ' ')"
assert_eq "it keeps the first row's time" "${first%% | *}" "${last%% | *}"
assert_contains "and its topic" "$last" '"the retry backoff fires twice per failure — find out why"'
assert_eq "the catalogue lists the session once" "1" \
  "$(bash -c '. "$0/bin/lib.sh"; sj_log_catalogue' "$APP" | grep -c "$sidt")"
run_hook "$(stop "$sidt" SessionEnd)"
assert_eq "ending again with nothing new adds nothing" "2" "$(grep -c "session=$sidt" "$LOG")"
SCRUBJAY_TOPIC="Retry fired twice: one wrapper too many" run_hook "$(stop "$sidt" SessionEnd)"
assert_contains "/sjlog's essence still lands after a turn wrote the row" \
  "$(grep "session=$sidt" "$LOG" | tail -n 1)" '"Retry fired twice: one wrapper too many"'

section "a checkpoint: every N turns or M minutes a turn publishes like the end"
sidc="c3c3c3c3-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sidc.jsonl"
ck="$(bash -c '. "$0/bin/lib.sh"; sj_progress_dir' "$APP")/checkpoint/$sidc"
grow() { printf '%s\n' "$(tail -n 1 "$proj/$sidc.jsonl")" >> "$proj/$sidc.jsonl"; }   # not tail f >> f: above
export SCRUBJAY_CHECKPOINT_TURNS=3 SCRUBJAY_CHECKPOINT_MIN=0
run_hook "$(stop "$sidc" Stop)"; grow; run_hook "$(stop "$sidc" Stop)"; grow
assert_eq "turns 1–2: the row the first turn wrote, nothing more" "1" "$(grep -c "session=$sidc" "$LOG")"
run_hook "$(stop "$sidc" Stop)"
assert_eq "turn 3: a checkpoint refreshes the row" "2" "$(grep -c "session=$sidc" "$LOG")"
assert_contains "  …with the grown size" "$(grep "session=$sidc" "$LOG" | tail -n 1)" "| size=$(wc -c < "$proj/$sidc.jsonl" | tr -d ' ')"
assert_eq "  …and counts again from zero" "0" "$(cut -d' ' -f1 "$ck")"
grow; run_hook "$(stop "$sidc" Stop)"
assert_eq "turn 4: ordinary again" "2" "$(grep -c "session=$sidc" "$LOG")"
export SCRUBJAY_CHECKPOINT_TURNS=0 SCRUBJAY_CHECKPOINT_MIN=1
printf '1 %s\n' "$(( $(date +%s) - 120 ))" > "$ck"; grow; run_hook "$(stop "$sidc" Stop)"
assert_eq "M minutes since the last: a checkpoint" "3" "$(grep -c "session=$sidc" "$LOG")"
export SCRUBJAY_CHECKPOINT_MIN=0
grow; run_hook "$(stop "$sidc" Stop)"; grow; run_hook "$(stop "$sidc" Stop)"
assert_eq "both 0: never" "3" "$(grep -c "session=$sidc" "$LOG")"
run_hook "$(stop "$sidc" SessionEnd)"
assert_no_file "the end removes its count" "$ck"
lockc="${TMPDIR:-/tmp}/scrubjay-publish-$sidc"
sleep 30 & holder=$!; mkdir -p "$lockc"; echo "$holder" > "$lockc/pid"
export SCRUBJAY_CHECKPOINT_TURNS=1
run_hook "$(stop "$sidc" Stop)"
assert_contains "a checkpoint that finds the session busy hands itself on in the mark" "$(cat "$lockc.pending" 2>/dev/null)" "checkpoint"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; rm -rf "$lockc" "$lockc.pending"
unset SCRUBJAY_CHECKPOINT_TURNS SCRUBJAY_CHECKPOINT_MIN

section "per turn: a turn that finds the session busy leaves a mark instead of racing it"
sidl="b2b2b2b2-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sidl.jsonl"
lock="${TMPDIR:-/tmp}/scrubjay-publish-$sidl"
sleep 30 & holder=$!
mkdir -p "$lock"; echo "$holder" > "$lock/pid"
run_hook "$(stop "$sidl" Stop)"
check "the mark is left for the holder" test -e "$lock.pending"
assert_eq "and the busy turn wrote nothing" "0" "$(grep -c "session=$sidl" "$LOG")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
run_hook "$(stop "$sidl" Stop)"
assert_eq "a dead holder's lock is taken over" "1" "$(grep -c "session=$sidl" "$LOG")"
check "the mark is consumed"  bash -c '! test -e "$1"' _ "$lock.pending"
sidn="d4d4d4d4-2222-4333-8444-555555555555"; cp "$FIXTURES/claude-session.jsonl" "$proj/$sidn.jsonl"
lockn="${TMPDIR:-/tmp}/scrubjay-publish-$sidn"; mkdir -p "$lockn"   # a holder killed before it wrote its pid
run_hook "$(stop "$sidn" Stop)"
assert_eq "a fresh lock without a pid is respected" "0" "$(grep -c "session=$sidn" "$LOG")"
rm -f "$lockn.pending"; touch -t "$(date -d '-5 min' +%Y%m%d%H%M 2>/dev/null || date -v-5M +%Y%m%d%H%M)" "$lockn"
run_hook "$(stop "$sidn" Stop)"
assert_eq "an old one is taken over" "1" "$(grep -c "session=$sidn" "$LOG")"
check "  …and released" bash -c '! test -e "$1"' _ "$lockn"
check "and the lock released" bash -c '! test -e "$1"' _ "$lock"

finish
