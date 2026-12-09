#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# hooks/push-guard.sh — a task agent pushes only to a branch `sj ctl claim` gives it. What must hold:
# silence outside task sessions, for an adopted task, and for commands that push nothing; a push to a
# free or the task's own branch passes (and is claimed); a push to a branch on origin the task did not
# create, a delete, tags, --all and `gh pr merge` are denied as hook JSON, naming the STATUS line.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
need_cmd python3 "push-guard" || { finish; exit $?; }

G="$APP/hooks/push-guard.sh"
T=88888888-1111-4222-8333-444444444444
RUN="$(bash -c '. "$1/bin/lib.sh"; sj_progress_dir' _ "$APP")"
mkdir -p "$SANDBOX/stubbin" "$RUN/tasks"
printf '#!/usr/bin/env bash\nexit 0\n' > "$SANDBOX/stubbin/fakegh"; chmod +x "$SANDBOX/stubbin/fakegh"
export PATH="$SANDBOX/stubbin:$PATH" SJ_CTL_GH=fakegh
unset CLAUDE_CODE_SESSION_ID SCRUBJAY_SESSION_ID SCRUBJAY_TASK_SESSION

O="$SANDBOX/origin.git"; C="$SANDBOX/clone"
git init -q --bare -b main "$O"
git clone -q "$O" "$C" 2>/dev/null
git -C "$C" -c user.name=t -c user.email=t@x commit -q --allow-empty -m base && git -C "$C" push -q origin main 2>/dev/null
git -C "$C" checkout -q -b sj/task-1
printf 'sid=%s\nbranch=sj/task-1\n' "$T" > "$RUN/tasks/sj-claude-clone"

# guard <command> [sid] — the hook's output for a Bash call in the clone
guard() {
  jq -nc --arg c "$1" --arg s "${2:-$T}" --arg d "$C" '{session_id: $s, tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | bash "$G"
}
denied() { jq -r 'select(.hookSpecificOutput.permissionDecision == "deny") | .hookSpecificOutput.permissionDecisionReason' <<<"$1"; }

section "silence where there is nothing to guard"
assert_eq "a command without a push" "" "$(guard 'git status && ls')"
assert_eq "not a task session: even main" "" "$(guard 'git push origin main' 99999999-1111-4222-8333-444444444444)"
mv "$RUN/tasks/sj-claude-clone" "$RUN/tasks/sj-claude-clone.adopted"
assert_eq "an adopted task is a person's again" "" "$(guard 'git push origin main')"
mv "$RUN/tasks/sj-claude-clone.adopted" "$RUN/tasks/sj-claude-clone"
assert_eq "another tool" "" "$(jq -nc --arg s "$T" '{session_id: $s, tool_name: "Read", tool_input: {file_path: "/push"}}' | bash "$G")"

section "pushes the task may make"
assert_eq "its worktree branch, implicitly" "" "$(guard 'git push')"
assert_eq "  …or as HEAD" "" "$(guard 'git push -u origin HEAD')"
assert_eq "a new branch" "" "$(guard 'git push -u origin feat/row')"
assert_contains "  …now claimed for it" "$(cat "$RUN/tasks/sj-claude-clone")" "|feat/row"
assert_eq "a refspec onto a new branch, after a cd" "" "$(guard "cd $C && git push origin HEAD:refs/heads/feat/two")"
assert_eq "git -C, forced onto its own branch" "" "$(guard "git -C $C push --force-with-lease origin sj/task-1")"

section "pushes that are not the task's"
out="$(denied "$(guard 'git push origin main')")"
assert_contains "main: denied" "$out" "main is not yours to push to"
assert_contains "  …the reason names the STATUS line" "$out" "STATUS: question collision"
assert_contains "the second of two pushes: denied" "$(denied "$(guard 'git push origin feat/row && git push origin main')")" "main is not yours"
assert_contains "a delete"      "$(denied "$(guard 'git push origin --delete feat/row')")" "deleting a remote branch"
assert_contains "  …as :branch" "$(denied "$(guard 'git push origin :feat/row')")" "deleting a remote branch"
assert_contains "tags"          "$(denied "$(guard 'git push --tags')")" "beyond this task's branch"
assert_contains "a tag refspec" "$(denied "$(guard 'git push origin v1:refs/tags/v1')")" "pushing a tag"
assert_contains "--all"         "$(denied "$(guard 'git push --all origin')")" "beyond this task's branch"
assert_contains "gh pr merge"   "$(denied "$(guard 'gh pr merge 7 --squash')")" "merging a pull request"
git -C "$C" checkout -q --detach
assert_contains "a detached HEAD: name the branch" "$(denied "$(guard 'git push origin HEAD')")" "detached HEAD"
git -C "$C" checkout -q sj/task-1
assert_contains "unreadable quoting: denied, not guessed" "$(denied "$(guard "git push origin 'feat")")" "could not be read"

finish
