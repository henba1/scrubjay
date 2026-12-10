#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# bin/sj-flow.sh — a workflow's coordinator. `sj ctl` and `claude` are stubs here: each scenario scripts
# the task agent's replies (one file per reply), the coordinator's decision and the review's verdicts,
# and checks what the coordinator sent, stopped and concluded.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
need_cmd python3 "flow" || { finish; exit $?; }
python3 -c 'import tomllib' 2>/dev/null || { skip "flow" "python3 has no tomllib (3.11+)"; finish; exit $?; }

F="$APP/bin/sj-flow.sh"
S="$SANDBOX/stub"; mkdir -p "$S" "$SANDBOX/repo"

# sj ctl: run prints its porcelain line; reply hands out $S/replies/<n> in order (exit $S/rc/<n> if set)
cat > "$S/ctl" <<'EOF'
#!/usr/bin/env bash
S="$(dirname "$0")"
printf '%s\n' "$*" >> "$S/ctl.calls"
case "$1" in
  run)   printf 'sj-claude-repo-task\t11111111-2222-4333-8444-555555555555\t%s\n' "$SANDBOX/repo" ;;
  reply) [ -f "$S/sleep" ] && sleep "$(cat "$S/sleep")"
         n=$(( $(cat "$S/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/n"
         [ -f "$S/rc/$n" ] && exit "$(cat "$S/rc/$n")"
         [ -f "$S/replies/$n" ] || exit 4
         cat "$S/replies/$n" ;;
  claim) [ -f "$S/claim_rc" ] || { echo "feat/row: free to push"; exit 0; }
         cat "$S/claim_out" >&2; exit "$(cat "$S/claim_rc")" ;;
  send|stop) ;;
esac
EOF
# claude -p: the decision prompt gets $S/decide; a review prompt the next of $S/verdicts/<n>
cat > "$S/claude" <<'EOF'
#!/usr/bin/env bash
S="$(dirname "$0")"
p="$(cat)"; printf '%s\n' "$*" >> "$S/claude.calls"
case "$p" in
  *"It asks:"*) cat "$S/decide" ;;
  *VERDICT*) n=$(( $(cat "$S/vn" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/vn"; cat "$S/verdicts/$n" ;;
esac
EOF
# gh: pr view gives the head branch; pr checks the next of $S/checks/<n> (the last one repeats), or none
cat > "$S/gh" <<'EOF'
#!/usr/bin/env bash
S="$(dirname "$0")"
case "$2" in
  view) echo feat/row ;;
  checks) ls "$S/checks"/* >/dev/null 2>&1 || { echo "no checks reported on the 'feat/row' branch" >&2; exit 1; }
          n=$(( $(cat "$S/cn" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/cn"
          [ -f "$S/checks/$n" ] || n="$(command ls "$S/checks" | sort -n | tail -n 1)"
          cat "$S/checks/$n" ;;
esac
EOF
chmod +x "$S/ctl" "$S/claude" "$S/gh"
export SJ_FLOW_CTL="$S/ctl" SJ_FLOW_CLAUDE="$S/claude" SJ_FLOW_GH="$S/gh" SANDBOX

spec() {  # spec <with-review 0|1> [max_rounds]
  local f="$SANDBOX/spec.toml"
  printf 'name = "spec"\nhost = "testhost"\ncwd = "%s"\ncoordinator_model = "claude-sonnet-5-5"\nmax_rounds = %s\nescalate = ["publishing a release"]\n[[steps]]\nrole = "task"\nprompt = "/readme check"\nworktree = true\n' \
    "$SANDBOX/repo" "${2:-2}" > "$f"
  [ "$1" = 1 ] && printf '[[steps]]\nrole = "review"\nprompt = "Review this pull request."\nmodel = "claude-sonnet-5-5"\n' >> "$f"
  python3 "$APP/bin/sj-job.py" spec "$f" > "$SANDBOX/spec.json"
}
fresh() { rm -rf "$S/replies" "$S/rc" "$S/verdicts" "$S/work" "$S"/n "$S"/vn "$S"/*.calls "$S/decide" "$S/claim_rc" "$S/claim_out" "$S/checks" "$S/cn" "$S/sleep"; mkdir -p "$S/replies" "$S/rc" "$S/verdicts"; }
reply() { printf '%s\n' "$2" > "$S/replies/$1"; }
flow() { bash "$F" "$SANDBOX/spec.json" "$S/work" >/dev/null 2>&1; echo $?; }
res() { jq -r ".$1" "$S/work/flow.result"; }
PR="https://github.com/acme/widget/pull/122"

section "the spec: steps make a workflow"
spec 1
assert_eq "two steps, task first" "task review" "$(jq -r '[.steps[].role] | join(" ")' "$SANDBOX/spec.json")"
assert_eq "no top-level prompt needed, no schedule" "0" "$(python3 "$APP/bin/sj-job.py" spec "$SANDBOX/spec.toml" >/dev/null 2>&1; echo $?)"
printf 'name="bad"\nhost="h"\ncwd="/x"\n[[steps]]\nrole="review"\nprompt="p"\ncolour=1\n' > "$SANDBOX/bad.toml"
err="$(python3 "$APP/bin/sj-job.py" spec "$SANDBOX/bad.toml" 2>&1 >/dev/null)"
assert_contains "the task comes first"        "$err" "one task step first"
assert_contains "an unknown step key is named" "$err" "step 1: unknown key 'colour'"

section "done, a PR, review approves: one question for the person — merge?"
fresh; spec 1
reply 1 "Added the missing row.
$PR
STATUS: done"
echo "VERDICT: approve" > "$S/verdicts/1"
assert_eq "exit: escalated" 10 "$(flow)"
assert_eq "the question" "approved by review: merge $PR?" "$(res reason)"
assert_eq "the PR is recorded" "$PR" "$(res pr)"
assert_contains "the task ran in a worktree, with the protocol" "$(head -n 1 "$S/ctl.calls")" "--worktree"
assert_contains "  …its prompt ends with the STATUS rules"     "$(cat "$S/ctl.calls")" "STATUS: done"
assert_contains "  …and names the escalation list, the spec's own too" "$(cat "$S/ctl.calls")" "publishing a release"
assert_contains "the PR's branch was claimed for the task agent" "$(grep '^claim' "$S/ctl.calls")" "claim feat/row --for 11111111-2222-4333-8444-555555555555"
assert_contains "  …the working rules ask the agent to claim before a push" "$(cat "$S/ctl.calls")" "sj ctl claim <branch>"
assert_contains "the task agent is stopped once approved" "$(tail -n 1 "$S/ctl.calls")" "stop 11111111"
assert_contains "the review is read-only" "$(cat "$S/claude.calls")" "Bash(gh pr diff:*)"
assert_eq "events: started, reply, claim, verdict, ci, end" "started reply claim reply verdict ci escalated" \
  "$(jq -r .event "$S/work/flow.jsonl" | tr '\n' ' ' | sed 's/ $//')"

section "a question the coordinator may answer: answered, then done"
fresh; spec 0
reply 1 "Should the section be a table or a list?
STATUS: question table or list?"
reply 2 "**STATUS: done**"
echo "ANSWER: a table, like the rest of the README" > "$S/decide"
assert_eq "exit: done" 0 "$(flow)"
assert_contains "the answer went to the task agent" "$(grep '^send' "$S/ctl.calls")" "a table, like the rest of the README"
assert_contains "  …and the next reply was awaited from then on" "$(grep '^reply' "$S/ctl.calls" | sed -n 2p)" "--since "
assert_contains "the decision is made by the coordinator's model" "$(cat "$S/claude.calls")" "--model claude-sonnet-5-5"

section "a question for the owner: escalated, the agent left running"
fresh; spec 0
reply 1 "STATUS: question may I push the row to PR #123's branch?"
echo "ESCALATE: another agent owns that branch" > "$S/decide"
assert_eq "exit: escalated" 10 "$(flow)"
assert_contains "the question, and why" "$(res reason)" "may I push the row to PR #123's branch? (another agent owns that branch)"
check "nothing was sent" bash -c '! grep -q "^send" "$1"' _ "$S/ctl.calls"
check "and it was not stopped" bash -c '! grep -q "^stop" "$1"' _ "$S/ctl.calls"

section "review asks for changes: back to the task agent, then approved"
fresh; spec 1
reply 1 "$PR
STATUS: done"
reply 2 "Fixed.
STATUS: done"
echo "VERDICT: changes list all four skills" > "$S/verdicts/1"
echo "VERDICT: approve" > "$S/verdicts/2"
assert_eq "exit: escalated (merge?)" 10 "$(flow)"
assert_contains "the reviewer's changes went to the task agent" "$(grep '^send' "$S/ctl.calls")" "list all four skills"
assert_eq "two reviews" 2 "$(grep -c . "$S/claude.calls")"
assert_contains "then the merge question" "$(res reason)" "merge $PR?"

section "review and task still apart after max_rounds: the person decides"
fresh; spec 1 2
reply 1 "$PR
STATUS: done"
reply 2 "STATUS: done"
echo "VERDICT: changes A" > "$S/verdicts/1"
echo "VERDICT: changes B" > "$S/verdicts/2"
assert_eq "exit: escalated" 10 "$(flow)"
assert_contains "after two rounds" "$(res reason)" "after 2 rounds"

section "no STATUS line: asked once, then escalated"
fresh; spec 0
reply 1 "All done I think."
reply 2 "Still no status."
assert_eq "exit: escalated" 10 "$(flow)"
assert_contains "it was asked for the STATUS line" "$(grep '^send' "$S/ctl.calls")" "STATUS line"
assert_contains "then escalated" "$(res reason)" "without a STATUS line"

section "models: a step's own, else the job's"
fresh; spec 0
reply 1 "STATUS: done"
flow >/dev/null
check "no model anywhere: none passed to the task" bash -c '! grep -q -- "--model" <(grep "^run" "$1")' _ "$S/ctl.calls"
fresh; spec 0; mkdir -p "$SANDBOX/m"; printf 'model = "claude-opus-5-5"\n' | cat - "$SANDBOX/spec.toml" > "$SANDBOX/m/spec.toml"
python3 "$APP/bin/sj-job.py" spec "$SANDBOX/m/spec.toml" > "$SANDBOX/spec.json"
reply 1 "STATUS: done"
flow >/dev/null
assert_contains "the job's model reaches the task agent" "$(grep '^run' "$S/ctl.calls")" "--model claude-opus-5-5"
fresh; printf 'model = "claude-haiku-5-5"\n' >> "$SANDBOX/m/spec.toml"
python3 "$APP/bin/sj-job.py" spec "$SANDBOX/m/spec.toml" > "$SANDBOX/spec.json"
reply 1 "STATUS: done"
flow >/dev/null
assert_contains "the task step's own model wins" "$(grep '^run' "$S/ctl.calls")" "--model claude-haiku-5-5"

section "collisions: the person decides, never the model"
fresh; spec 1
reply 1 "$PR
STATUS: done"
echo 5 > "$S/claim_rc"
printf 'sj: feat/row is not yours to push to:\n  agent 99999999 (working) has it checked out in ~/w\n' > "$S/claim_out"
assert_eq "the PR's branch is another agent's: escalated" 10 "$(flow)"
assert_contains "  …as a collision, naming the other agent" "$(res reason)" "collision on $PR (feat/row): agent 99999999 (working)"
check "  …before any review" test ! -f "$S/claude.calls"
check "  …and the task agent is left running" bash -c '! grep -q "^stop" "$1"' _ "$S/ctl.calls"
fresh; spec 0
reply 1 "STATUS: question collision: feat/row: it is on origin, and this agent did not create it"
assert_eq "a collision the agent reports: escalated" 10 "$(flow)"
assert_contains "  …with what claim said" "$(res reason)" "collision: feat/row: it is on origin"
check "  …without asking a model" test ! -f "$S/claude.calls"

section "CI before the merge question"
export SJ_FLOW_CI_POLL=0
approved() { fresh; spec 1; mkdir -p "$S/checks"; reply 1 "$PR
STATUS: done"; echo "VERDICT: approve" > "$S/verdicts/1"; }
approved; echo '[{"name":"test","bucket":"pass"},{"name":"lint","bucket":"skipping"}]' > "$S/checks/1"
assert_eq "green: escalated as before" 10 "$(flow)"
assert_eq "  …the plain merge question" "approved by review: merge $PR?" "$(res reason)"
approved; echo '[{"name":"test","bucket":"fail"},{"name":"lint","bucket":"pass"}]' > "$S/checks/1"
flow >/dev/null
assert_eq "red: the question names the failing check" "approved by review, but CI fails: test: merge $PR anyway?" "$(res reason)"
approved; echo '[{"name":"test","bucket":"pending"}]' > "$S/checks/1"; echo '[{"name":"test","bucket":"pass"}]' > "$S/checks/2"
flow >/dev/null
assert_eq "pending, then green: waited for" "approved by review: merge $PR?" "$(res reason)"
assert_eq "  …asked twice" "2" "$(cat "$S/cn")"
approved; echo '[{"name":"test","bucket":"pending"},{"name":"cov","bucket":"cancel"}]' > "$S/checks/1"
SCRUBJAY_FLOW_CI_WAIT=0 flow >/dev/null
assert_eq "still running at the limit: named, not waited on forever" \
  "approved by review, but CI fails: cov; still running after 0s: test: merge $PR anyway?" "$(res reason)"
approved; printf '#!/usr/bin/env bash\n[ "$2" = view ] && { echo feat/row; exit 0; }\necho "HTTP 502" >&2; exit 1\n' > "$SANDBOX/gh-down"; chmod +x "$SANDBOX/gh-down"
SJ_FLOW_GH="$SANDBOX/gh-down" flow >/dev/null
assert_contains "checks unreadable: said so, not taken as green" "$(res reason)" "CI unknown"
unset SJ_FLOW_CI_POLL

section "step fields: skill, profile, max_turns; the job's timeout as the run's budget"
B="$SANDBOX/b"; mkdir -p "$B"; echo '{"permissions": {"allow": ["Bash(git push:*)"]}}' > "$B/task.json"
bspec() {  # bspec <job lines> <task lines> [review lines] — $B/spec.toml, compiled to $SANDBOX/spec.json
  printf 'name = "spec"\nhost = "testhost"\ncwd = "%s"\n%b\n[[steps]]\nrole = "task"\n%b\n' "$SANDBOX/repo" "$1" "$2" > "$B/spec.toml"
  [ -n "${3:-}" ] && printf '[[steps]]\nrole = "review"\n%b\n' "$3" >> "$B/spec.toml"
  python3 "$APP/bin/sj-job.py" spec "$B/spec.toml" > "$SANDBOX/spec.json"
}
bspec '' 'skill = "readme"\nprompt = "check"'
assert_eq "a skill is its slash command, the prompt its argument" "/readme check" "$(jq -r '.steps[0].prompt' "$SANDBOX/spec.json")"
bspec '' 'skill = "/readme"'
assert_eq "  …a leading / is fine, the prompt optional" "/readme" "$(jq -r '.steps[0].prompt' "$SANDBOX/spec.json")"
err="$(bspec '' 'model = "m"' 2>&1)"
assert_contains "neither prompt nor skill: refused" "$err" "'prompt' or 'skill' is required"
err="$(bspec '' 'prompt = "p"' 'prompt = "r"\nmax_turns = 3' 2>&1)"
assert_contains "max_turns on a review: refused" "$err" "on the task step only"
err="$(bspec '' 'prompt = "p"\nmax_turns = 0' 2>&1)"
assert_contains "max_turns 0: refused" "$err" "whole number of replies"
err="$(bspec '' 'prompt = "p"\nprofile = "nope.json"' 2>&1)"
assert_contains "a missing step profile: named" "$err" "step 1: profile 'nope.json' not found"
bspec 'profile = "task.json"' 'prompt = "p"' 'prompt = "r"'
assert_eq "the job's profile is the task step's default, beside the spec; the review never inherits it" "$B/task.json," "$(jq -r '[.steps[].profile] | join(",")' "$SANDBOX/spec.json")"

fresh; bspec 'permission_mode = "acceptEdits"' 'prompt = "p"\nprofile = "task.json"' 'prompt = "r"\nprofile = "task.json"'
reply 1 "$PR
STATUS: done"
echo "VERDICT: approve" > "$S/verdicts/1"
flow >/dev/null
assert_contains "a profile: the task agent starts with its settings and the job's mode" "$(grep '^run' "$S/ctl.calls")" "--settings $B/task.json --permission-mode acceptEdits"
assert_contains "  …the review gets its own" "$(cat "$S/claude.calls")" "--settings $B/task.json"
fresh; bspec 'profile = "task.json"' 'prompt = "p"' 'prompt = "r"'
reply 1 "$PR
STATUS: done"
echo "VERDICT: approve" > "$S/verdicts/1"
flow >/dev/null
assert_contains "a job's profile: the task agent gets it" "$(grep '^run' "$S/ctl.calls")" "--settings $B/task.json"
check "  …the review does not: it stays read-only" bash -c '! grep -q -- "--settings" "$1"' _ "$S/claude.calls"
fresh; spec 0; reply 1 "STATUS: done"; flow >/dev/null
check "no profile: neither, as before" bash -c '! grep -qE -- "--settings|--permission-mode" <(grep "^run" "$1")' _ "$S/ctl.calls"

fresh; bspec '' 'prompt = "p"\nmax_turns = 1'
reply 1 "STATUS: question table or list?"
echo "ANSWER: a table" > "$S/decide"
assert_eq "max_turns reached: escalated" 10 "$(flow)"
check "  …without asking the decider first" test ! -s "$S/claude.calls"
assert_contains "  …as a budget hit" "$(res reason)" "budget hit, max_turns = 1 reached"
check "  …nothing more was sent" bash -c '! grep -q "^send" "$1"' _ "$S/ctl.calls"
assert_contains "  …the agent stopped, and how to go on" "$(res reason)" "was stopped: sj resume 11111111"
fresh; bspec '' 'prompt = "p"\nmax_turns = 2'
reply 1 "STATUS: question table or list?"; reply 2 "STATUS: done"
echo "ANSWER: a table" > "$S/decide"
assert_eq "within max_turns: done" 0 "$(flow)"

fresh; bspec 'timeout = "1s"' 'prompt = "p"\ntimeout = "30min"'
echo 2 > "$S/sleep"; reply 1 "STATUS: question table or list?"
echo "ANSWER: a table" > "$S/decide"
assert_eq "over the job's timeout: escalated" 10 "$(flow)"
assert_contains "  …as a budget hit" "$(res reason)" "budget hit, the run is over its timeout of 1s"
fresh; bspec 'timeout = "10s"' 'prompt = "p"\ntimeout = "30min"'   # 10 s: starting up must not use it all, even on a Pi
echo 11 > "$S/sleep"; echo 4 > "$S/rc/1"
flow >/dev/null
assert_contains "still working at the deadline: a budget hit, not a turn timeout" "$(res reason)" "budget hit"
assert_contains "  …interrupted before it is stopped" "$(grep -E '^(interrupt|stop)' "$S/ctl.calls" | cut -d' ' -f1 | tr '\n' ' ')" "interrupt stop"
rm -f "$S/sleep"

section "a permission prompt, a block, a timeout"
fresh; spec 0; echo 3 > "$S/rc/1"
assert_eq "permission prompt: escalated" 10 "$(flow)"
assert_contains "  …with where to attach" "$(res reason)" "sj attach 11111111"
fresh; spec 0; reply 1 "STATUS: blocked gh is not authenticated"
assert_eq "blocked: escalated" 10 "$(flow)"
assert_contains "  …with why" "$(res reason)" "gh is not authenticated"
fresh; spec 0
assert_eq "still working: timeout" 124 "$(flow)"
assert_contains "  …and the agent stopped" "$(tail -n 1 "$S/ctl.calls")" "stop 11111111"

section "sj job run: a workflow's record, and the push asks the question"
fresh
mkdir -p "$SCRUBJAY_DATA/jobs"; spec 1; cp "$SANDBOX/spec.toml" "$SCRUBJAY_DATA/jobs/spec.toml"
printf 'notify = "cat > %s/notified.json"\n' "$SANDBOX" | cat - "$SCRUBJAY_DATA/jobs/spec.toml" > "$SANDBOX/t" && mv "$SANDBOX/t" "$SCRUBJAY_DATA/jobs/spec.toml"
reply 1 "$PR
STATUS: done"
echo "VERDICT: approve" > "$S/verdicts/1"
bash "$APP/bin/sj-job.sh" run spec >/dev/null 2>&1; rc=$?
assert_eq "an escalated run is no failure" 0 "$rc"
rec="$(ls "$HOME/.scrubjay/run/jobs/spec/"*.run | tail -n 1)"
assert_eq "status escalated" escalated "$(jq -r .status "$rec")"
assert_eq "its reason is the question" "approved by review: merge $PR?" "$(jq -r .reason "$rec")"
assert_eq "the steps are in the record" 7 "$(jq '.flow | length' "$rec")"
assert_eq "the PR too" "$PR" "$(jq -r .pr "$rec")"
assert_eq "the notify hook got it" escalated "$(jq -r .status "$SANDBOX/notified.json" 2>/dev/null)"
out="$(SJ_JOB_UNIT_DIR="$SANDBOX/units" SJ_JOB_SYSTEMCTL=true bash "$APP/bin/sj-doctor.sh" jobs 2>&1 | sed "s/\x1b\[[0-9;]*m//g")"
assert_contains "the doctor: by hand only, no missing timer" "$out" "no schedule, run by hand"
assert_contains "  …and the question as a note, not a ✗" "$out" "approved by review: merge"

finish
