#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# PreToolUse guard (Bash): a task agent pushes only to a branch `sj ctl claim` gives it.
#
# The working rules of a workflow (bin/sj-flow.sh) ask the task agent to claim a branch before every
# push; this makes it so. For a task session only (its sid in a live record under <run>/tasks/; an
# adopted task is a person's again and is left alone), each `git push` in the command is read the way
# git would: the branch each refspec lands on, or the current branch when none is named. Every branch
# must pass `sj ctl claim <branch> --for <sid>`. Refused outright, as the owner's: deleting a remote
# branch, pushing tags, --all / --mirror, and `gh pr merge`. A push whose branch cannot be told
# (detached HEAD) is refused too: name it.
#
# A refusal is Claude Code's hook JSON, permissionDecision "deny", whose reason tells the agent to
# end with `STATUS: question collision: …`. Silence otherwise. A push hidden inside a script or
# `bash -c` is not seen here: the coordinator's own claim on the PR's branch is the backstop.
# bin/claude-sync.sh registers it on PreToolUse, matcher Bash.
[ "${SCRUBJAY_NO_HOOKS:-0}" = "1" ] && exit 0
input="$(cat 2>/dev/null)" || exit 0
case "$input" in *push*|*merge*) ;; *) exit 0 ;; esac   # the common case: nothing to look at
APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" || exit 0
. "$APP/bin/lib.sh" 2>/dev/null || exit 0
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || exit 0
[ "$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" = Bash ] || exit 0
sid="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
[ -n "$sid" ] || exit 0
task=""
for f in "$(sj_progress_dir)"/tasks/*; do
  case "$f" in *.adopted) continue ;; esac
  [ -f "$f" ] && grep -qx "sid=$sid" "$f" && { task="$f"; break; }
done
[ -n "$task" ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"; [ -n "$cwd" ] || cwd="$PWD"

deny() {
  jq -nc --arg r "$1
Do not push another way. End your reply with: STATUS: question collision: <branch>: <this reason>" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}

# targets — one line per push: "branch<TAB>dir", or "deny<TAB>why"
targets="$(SJ_PG_CMD="$cmd" SJ_PG_CWD="$cwd" python3 -I - <<'PY'
import os, shlex, subprocess
cmd, cwd = os.environ["SJ_PG_CMD"], os.environ["SJ_PG_CWD"]
def out(*a): print("\t".join(a))
def current(d):
    try:
        b = subprocess.run(["git", "-C", d, "branch", "--show-current"], capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception:
        b = ""
    return b
try:
    lx = shlex.shlex(cmd, posix=True, punctuation_chars=";&|()")
    lx.whitespace_split = True
    toks = list(lx)
except ValueError:
    out("deny", "the command could not be read to check its push: name the branch plainly (git push origin <branch>)")
    raise SystemExit
segs, cur = [], []
for t in toks:
    if t and set(t) <= set(";&|()"):
        segs.append(cur); cur = []
    else:
        cur.append(t)
segs.append(cur)
d = cwd
for s in segs:
    while s and "=" in s[0] and not s[0].startswith("-") and s[0].split("=", 1)[0].isidentifier():
        s = s[1:]                                     # VAR=value prefixes
    if not s:
        continue
    if s[0] == "cd" and len(s) > 1:
        d = os.path.join(d, os.path.expanduser(s[1])); continue
    if s[0] == "gh" and s[1:3] == ["pr", "merge"]:
        out("deny", "merging a pull request is the owner's decision"); continue
    if s[0] != "git":
        continue
    i, gd = 1, d
    while i < len(s) and s[i].startswith("-"):        # git's own options
        if s[i] == "-C" and i + 1 < len(s):
            gd = os.path.join(gd, os.path.expanduser(s[i + 1])); i += 2
        elif s[i] in ("-c", "--git-dir", "--work-tree", "--namespace") and i + 1 < len(s):
            i += 2
        else:
            i += 1
    if i >= len(s) or s[i] != "push":
        continue
    args, pos, j = s[i + 1:], [], 0
    while j < len(args):
        a = args[j]
        if a in ("-d", "--delete"):
            out("deny", "deleting a remote branch is the owner's decision"); pos = None; break
        if a in ("--all", "--branches", "--mirror", "--tags", "--follow-tags"):
            out("deny", f"git push {a} reaches beyond this task's branch"); pos = None; break
        if a in ("-o", "--push-option", "--repo", "--receive-pack", "--exec"):
            j += 2; continue
        if a == "--":
            pos += args[j + 1:]; break
        if not a.startswith("-"):
            pos.append(a)
        j += 1
    if pos is None:
        continue
    refs = pos[1:]
    if not refs:
        b = current(gd)
        out(*(("branch", b, gd) if b else ("deny", "a push from a detached HEAD: name the branch (git push origin HEAD:<branch>)")))
        continue
    for r in refs:
        r = r.lstrip("+")
        src, _, dst = r.partition(":")
        if ":" in r and not src:                      # ":branch" deletes it
            out("deny", "deleting a remote branch is the owner's decision"); continue
        dst = dst or src
        if dst.startswith("refs/tags/"):
            out("deny", "pushing a tag is the owner's decision"); continue
        dst = dst.removeprefix("refs/heads/")
        if dst == "HEAD":
            dst = current(gd)
            if not dst:
                out("deny", "a push from a detached HEAD: name the branch (git push origin HEAD:<branch>)"); continue
        out("branch", dst, gd)
PY
)"
[ -n "$targets" ] || exit 0
TAB="$(printf '\t')"
while IFS="$TAB" read -r kind a b; do
  case "$kind" in
    deny) deny "$a" ;;
    branch)
      res="$(bash "$APP/bin/sj.sh" ctl claim "$a" --for "$sid" --cwd "$b" 2>&1)" ||
        deny "$(printf '%s' "$res" | sed 's/^sj: //')" ;;
  esac
done <<<"$targets"
exit 0
