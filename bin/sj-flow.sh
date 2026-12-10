#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
#
# sj-flow.sh — a workflow's coordinator: runs a job's [[steps]] (one task, then at most one review)
# through `sj ctl`, decides what it may, and hands the rest to a person. Started by bin/sj-job.sh.
#
#   bash sj-flow.sh <spec.json> <work-dir>
#
# The task agent is a kept task agent (sj ctl run): visible and steerable while it works. Its prompt
# ends with PROTOCOL, so every reply ends with a STATUS line the coordinator reads; prose is never parsed
# for intent. A question goes to a short `claude -p` decision: answered, or escalated when it touches
# the escalation list; a collision (a branch another agent, task or PR owns: `sj ctl claim`) always is,
# and the PR's branch is claimed for the task agent before the review. The review is a fresh
# read-only `claude -p` whose VERDICT line approves or sends changes back to the task agent, at most
# max_rounds times. The task step's max_turns and the job's timeout are the run's budget: over either,
# the task agent is stopped and the person asked; the review, the decisions and the CI wait are capped
# to what is left of it. An approved PR's CI checks are awaited
# (SCRUBJAY_FLOW_CI_WAIT, default 600 s) and named in the merge question when they fail or still run.
# What needs a person ends the run as `escalated`, with the question as its reason: bin/sj-job.sh
# records it and the push asks it.
#
# Out: <work>/flow.jsonl (one event per line) and <work>/flow.result
# ({status, reason, pr, task_session}). Exit 0 done, 10 escalated, 124 timeout, 1 failed.
set -uo pipefail
APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" || exit 1
. "$APP/bin/lib.sh"
sj_load_config

SPEC="${1:?usage: sj-flow.sh <spec.json> <work-dir>}" WORK="${2:?usage: sj-flow.sh <spec.json> <work-dir>}"
mkdir -p "$WORK" || exit 1
if [ -n "${SJ_FLOW_CTL:-}" ]; then CTL=("$SJ_FLOW_CTL"); else CTL=(bash "$APP/bin/sj.sh" ctl); fi
CLAUDE="${SJ_FLOW_CLAUDE:-claude}"
GH="${SJ_FLOW_GH:-gh}"
EV="$WORK/flow.jsonl"
TAB="$(printf '\t')"
MAXQ="${SCRUBJAY_FLOW_MAX_QUESTIONS:-3}"
CIWAIT="${SCRUBJAY_FLOW_CI_WAIT:-600}"

jf() { jq -r "$1" "$SPEC"; }
cap() {  # cap <seconds> — no more than what is left of the run's budget (at least 1)
  local l=$(( DEADLINE - $(date +%s) )); [ "$l" -ge 1 ] || l=1
  if [ "$1" -lt "$l" ]; then echo "$1"; else echo "$l"; fi
}
ev() {  # ev <step> <event> <text>
  jq -nc --arg step "$1" --arg event "$2" --arg text "$3" '{t: (now | todate), step: $step, event: $event, text: $text}' >> "$EV"
}

ESCALATE_ALWAYS="merging a pull request; pushing to a branch you did not create, or one another agent or pull request owns; secrets, tokens or credentials; deleting data, branches or files beyond the task; anything irreversible or seen outside the repository other than opening or updating this task's pull request"
EXTRA="$(jq -r '.escalate | join("; ")' "$SPEC")"
ESCALATE="$ESCALATE_ALWAYS${EXTRA:+; $EXTRA}"

PROTOCOL="Working rules for this task, from the coordinator that started you:
- Never do any of these yourself; ask instead: $ESCALATE.
- Before every git push, run: sj ctl claim <branch>. If it refuses, do not push; end with
  STATUS: question collision: <branch>: <what it said>
- End every reply with exactly one last line:
  STATUS: done          when the task is complete
  STATUS: question <q>  when you need a decision before going on (then stop and wait)
  STATUS: blocked <why> when you cannot go on
- If you opened or updated a pull request, put its URL on a line of its own before the STATUS line."

status_of() { printf '%s\n' "$1" | grep -E '^[*_` ]*STATUS:' | tail -n 1 | sed -E 's/^[*_` ]*STATUS:[*_` ]*//; s/[*_`]+$//'; }
pr_of()     { printf '%s\n' "$1" | grep -Eo 'https://github\.com/[^[:space:])>`*]+/pull/[0-9]+' | tail -n 1; }

result() {  # result <status> <reason> — writes flow.result and exits with the status's code
  jq -nc --arg status "$1" --arg reason "$2" --arg pr "${PR:-}" --arg sid "${SID:-}" \
    '{status: $status, reason: $reason, pr: $pr, task_session: $sid}' > "$WORK/flow.result"
  ev flow "$1" "$2"
  case "$1" in ok) exit 0 ;; escalated) exit 10 ;; timeout) exit 124 ;; *) exit 1 ;; esac
}
stop_task() { [ -n "${SID:-}" ] && "${CTL[@]}" stop "$SID" >> "$WORK/flow.log" 2>&1; return 0; }
hand_over() {  # the task agent stays for the person: no longer a task the reaper stops when idle
  [ -n "${NAME:-}" ] && mv -f "$(sj_task_file "$NAME")" "$(sj_task_file "$NAME").adopted" 2>/dev/null
  return 0
}

decide() {  # decide <question> — "ANSWER: …" or "ESCALATE: …", one line
  local q="$1" out
  out="$(cd "$TCWD" 2>/dev/null && printf '%s' "You coordinate an agent working on this task:
$TASK_PROMPT

It asks: $q

Things only the owner decides: $ESCALATE. Escalate also when the answer is a judgement about the owner's
intent that the task does not settle. Otherwise answer it yourself, decisively and briefly; you may read
the repository to do so.
Reply with exactly one line: ANSWER: <the answer> or ESCALATE: <why the owner must decide>." |
    sj_timeout "$(cap 300)" "$CLAUDE" -p ${CMODEL:+--model "$CMODEL"} --permission-mode dontAsk \
      --allowedTools Read Grep Glob 2>> "$WORK/stderr.log")"
  printf '%s\n' "$out" | grep -E '^(ANSWER|ESCALATE):' | tail -n 1
}

review() {  # review — "VERDICT: approve" or "VERDICT: changes …"
  local out
  out="$(cd "$TCWD" 2>/dev/null && printf '%s' "$(jq -r '.steps[1].prompt' "$SPEC")

The task was:
$TASK_PROMPT

Its pull request: $PR (read it with gh pr view / gh pr diff). Review only what the task asked for.
End with exactly one last line: VERDICT: approve, or VERDICT: changes <what must change, concretely>." |
    sj_timeout "$(cap "$(jq -r '.steps[1].timeout_s' "$SPEC")")" "$CLAUDE" -p \
      ${RMODEL:+--model "$RMODEL"} ${RPROF:+--settings "$RPROF"} --permission-mode dontAsk \
      --allowedTools Read Grep Glob "Bash(gh pr view:*)" "Bash(gh pr diff:*)" "Bash(git diff:*)" "Bash(git log:*)" \
      2>> "$WORK/stderr.log")"
  ev review reply "$(printf '%s' "$out" | tail -c 4000)"
  printf '%s\n' "$out" | grep -E '^[*_` ]*VERDICT:' | tail -n 1 | sed -E 's/^[*_` ]*VERDICT:[*_` ]*//; s/[*_`]+$//'
}

# collision_check — the PR's head branch, claimed for the task agent: another live agent on it, another
# task's claim, or a branch the task did not create ends the run with the person (bin/sj.sh ctl_claim)
collision_check() {
  local head out
  head="$(cd "$TCWD" 2>/dev/null && sj_timeout 30 "$GH" pr view "$PR" --json headRefName -q .headRefName 2>> "$WORK/stderr.log")"
  [ -n "$head" ] || { hand_over; result escalated "collision check: could not read the head branch of $PR"; }
  out="$("${CTL[@]}" claim "$head" --for "$SID" --cwd "$TCWD" 2>&1)" && { ev coordinator claim "$out"; return 0; }
  ev coordinator collision "$out"
  hand_over; result escalated "collision on $PR ($head): $(printf '%s' "$out" | sed '1d; s/^ *//' | paste -sd ';' - | sed 's/;/; /g')"
}

# ci — the PR's checks once none is pending, or after CIWAIT s: "" when all passed or there are none,
# else what the person should know before merging ("CI fails: test; still running: coverage")
ci() {
  local w; w="$(cap "$CIWAIT")"
  local end=$(( $(date +%s) + w )) j fail pend
  while :; do
    j="$(cd "$TCWD" 2>/dev/null && sj_timeout 60 "$GH" pr checks "$PR" --json name,bucket 2>&1)"
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$j"; then
      case "$j" in *"no checks"*) return 0 ;; esac
      echo "CI unknown (gh pr checks failed)"; return 0
    fi
    fail="$(jq -r '[.[] | select(.bucket == "fail" or .bucket == "cancel") | .name] | unique | join(", ")' <<<"$j")"
    pend="$(jq -r '[.[] | select(.bucket == "pending") | .name] | unique | join(", ")' <<<"$j")"
    [ -n "$pend" ] && [ "$(date +%s)" -lt "$end" ] && { sleep "${SJ_FLOW_CI_POLL:-30}"; continue; }
    printf '%s' "${fail:+CI fails: $fail}${fail:+${pend:+; }}${pend:+still running after ${w}s: $pend}"
    return 0
  done
}

# budget <what> [working] — over the run's budget: the task agent stops (interrupted first when it is
# working), so spending stops; it can be resumed. The person decides how to go on.
budget() {
  local how
  ev coordinator budget "$1"
  if [ "${2:-0}" = 1 ]; then
    "${CTL[@]}" interrupt "$SID" >> "$WORK/flow.log" 2>&1
    "${CTL[@]}" wait "$SID" --timeout 30 >> "$WORK/flow.log" 2>&1
  fi
  if [ -n "$SID" ] && "${CTL[@]}" stop "$SID" >> "$WORK/flow.log" 2>&1; then how="was stopped: sj resume ${SID:0:8} goes on"
  else hand_over; how="could not be stopped: sj attach ${SID:0:8}"; fi
  result escalated "budget hit, $1: the task agent $how"
}
# spend [time] — before the task agent is given more work: within max_turns and the run's timeout
spend() {
  [ "${1:-}" != time ] && [ "$MAXT" -gt 0 ] && [ "$TURNS" -ge "$MAXT" ] && budget "max_turns = $MAXT reached"
  [ "$(date +%s)" -lt "$DEADLINE" ] || budget "the run is over its timeout of $JOBT"
  return 0
}

# until_done — the task agent's turns until STATUS: done; questions decided or escalated on the way
until_done() {
  local reply rc st asked=0 nudged=0 d p wait
  while :; do
    spend time
    wait=$(( DEADLINE - $(date +%s) )); [ "$wait" -lt "$TSEC" ] || wait="$TSEC"
    reply="$("${CTL[@]}" reply "$SID" --wait "$wait" --since "$SINCE" 2>> "$WORK/flow.log")"; rc=$?
    case "$rc" in
      0) TURNS=$((TURNS + 1)) ;;
      3) hand_over; result escalated "the task agent waits at a permission prompt: sj attach ${SID:0:8}" ;;
      4) [ "$(date +%s)" -lt "$DEADLINE" ] || budget "the run is over its timeout of $JOBT" 1
         stop_task; result timeout "the task agent was still working after $TSEC s" ;;
      *) result failed "the task agent is gone" ;;
    esac
    ev task reply "$(printf '%s' "$reply" | tail -c 4000)"
    p="$(pr_of "$reply")"; [ -n "$p" ] && PR="$p"
    st="$(status_of "$reply")"
    case "$st" in
      done*) [ -z "$PR" ] || collision_check; return 0 ;;
      question*)
        asked=$((asked + 1)); st="${st#question}"; st="${st# }"
        case "$st" in collision*) ev coordinator decision "ESCALATE: a collision is the owner's"
                                  hand_over; result escalated "the task agent asks: $st" ;; esac
        [ "$asked" -le "$MAXQ" ] || { hand_over; result escalated "question $asked, more than $MAXQ: $st"; }
        spend   # max_turns already reached: no decision is worth asking for
        d="$(decide "$st")"; ev coordinator decision "$d"
        spend time
        case "$d" in
          ANSWER:*) spend; SINCE="$(date +%s)"; "${CTL[@]}" send "$SID" -- "${d#ANSWER: }" >> "$WORK/flow.log" 2>&1 \
                      || { hand_over; result escalated "could not answer the task agent: $st"; } ;;
          *) hand_over; result escalated "the task agent asks: $st${d:+ (${d#ESCALATE: })}" ;;
        esac ;;
      blocked*) hand_over; result escalated "the task agent is blocked: ${st#blocked }" ;;
      *)
        [ "$nudged" = 0 ] || { hand_over; result escalated "the task agent ends without a STATUS line: sj ctl read ${SID:0:8}"; }
        spend; nudged=1; SINCE="$(date +%s)"
        "${CTL[@]}" send "$SID" -- "End your reply with the STATUS line the working rules ask for." >> "$WORK/flow.log" 2>&1 ;;
    esac
  done
}

# ---- run ----
TASK_PROMPT="$(jf '.steps[0].prompt')"
TSEC="$(jf '.steps[0].timeout_s')"
CMODEL="$(jf '.coordinator_model // empty')"
TMODEL="$(jf '(.steps[0].model | select(. != "")) // .model // empty')"   # a step's model, else the job's
RMODEL="$(jf '(.steps[1].model | select(. != "")) // .model // empty')"
RPROF="$(jf '.steps[1].profile // empty')"
ROUNDS="$(jf '.max_rounds')"
MAXT="$(jf '.steps[0].max_turns // 0')" TURNS=0
JOBT="$(jf .timeout)" DEADLINE=$(( $(date +%s) + $(jf '.timeout_s') ))   # the whole run's budget
PR="" SID="" NAME="" TCWD=""
args=(run --porcelain --cwd "$(jf .cwd)")
[ -n "$TMODEL" ] && args+=(--model "$TMODEL")
# a profile: its settings, merged with the user's, and the job's permission mode for what neither allows
# (dontAsk: denied, never asked)
TPROF="$(jf '.steps[0].profile // empty')"
[ -n "$TPROF" ] && args+=(--settings "$TPROF" --permission-mode "$(jf .permission_mode)")
[ "$(jf '.steps[0].worktree')" = true ] && args+=(--worktree)
line="$("${CTL[@]}" "${args[@]}" -- "$TASK_PROMPT

$PROTOCOL" 2>> "$WORK/flow.log" | tail -n 1)"
IFS="$TAB" read -r NAME SID TCWD <<<"$line"
[ -n "$SID" ] || result failed "the task agent did not start: $(tail -n 1 "$WORK/flow.log" 2>/dev/null)"
ev task started "$NAME $SID $TCWD"
SINCE=0
until_done

if [ "$(jf '.steps | length')" -lt 2 ]; then stop_task; result ok "done${PR:+: $PR}"; fi
[ -n "$PR" ] || { stop_task; result ok "done, no pull request to review"; }
round=1
while :; do
  spend time
  v="$(review)"; ev review verdict "$v"
  [ -n "$v" ] || spend time
  case "$v" in
    approve*) break ;;
    changes*)
      [ "$round" -lt "$ROUNDS" ] || { hand_over; result escalated "review still asks for changes after $round rounds on $PR: ${v#changes }"; }
      spend; round=$((round + 1)); SINCE="$(date +%s)"
      "${CTL[@]}" send "$SID" -- "The reviewer asks for changes to $PR: ${v#changes }
Make them, push to the same pull request, and end with the STATUS line." >> "$WORK/flow.log" 2>&1 \
        || { hand_over; result escalated "could not send the review to the task agent: ${v#changes }"; }
      until_done ;;
    *) hand_over; result escalated "the review gave no VERDICT on $PR: sj job log" ;;
  esac
done
c="$(ci)"; ev coordinator ci "${c:-all checks passed}"
stop_task
if [ -n "$c" ]; then result escalated "approved by review, but $c: merge $PR anyway?"
else result escalated "approved by review: merge $PR?"; fi
