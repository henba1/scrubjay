#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# The session viewer (bin/sj-view.sh + view/sj_view.py): started on demand, reachable only with its
# token, a map of the catalogue with forks as edges, and gone again on stop, on the page's Stop
# button, or after its idle time.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
need_cmd python3 "session viewer" || { finish; exit 0; }
need_cmd curl "session viewer" || { finish; exit 0; }

export SCRUBJAY_RUN_DIR="$SANDBOX/run"
STATE="$SCRUBJAY_RUN_DIR/view.json"
LOG="$SCRUBJAY_DATA/logs/testhost.log"
P="aaaaaaaa-1111-4111-8111-111111111111"   # parent
C="bbbbbbbb-2222-4222-8222-222222222222"   # its fork
O="ses_0123456789abcdefGHIJKL"             # an opencode session
X="cccccccc-3333-4333-8333-333333333333"   # started on another machine, continued here
Y="99999999-3333-4333-8333-333333333333"   # another machine's alone
today="$(date +%Y-%m-%d)"
{
  echo "$today 09:00 | testhost | /home/user/widget-api | \"Retry backoff fires twice\" | session=$P | harness=claude | model=claude-opus-4-8 | turns=5 | size=2048"
  echo "$today 09:00 | testhost | /home/user/widget-api | \"Retry backoff + jitter\" | session=$P | harness=claude | model=claude-opus-4-8 | turns=9 | size=4096 | prompts=3 | summary=Armed the retry timer once; PR #42 merged."
  echo "$today 10:00 | testhost | /home/user/widget-api | \"Jitter experiment\" | session=$C | harness=claude | model=claude-opus-4-8 | turns=2 | size=1024 | forked_from=$P"
  echo "$today 12:00 | laptop | /home/user/widget-api | \"Laptop-side fix\" | session=$X | harness=claude | turns=4 | size=700"
  echo "$today 14:00 | testhost | /home/user/widget-api | \"Laptop-side fix, finished here\" | session=$X | harness=claude | turns=9 | size=1700 | resumed_from=laptop:$X"
  echo "$today 15:00 | testhost | /home/user/widget-api | \"Port the client to opencode\" | session=$O | model= | turns=3 | size=900 | resumed_from=laptop:$X"
  echo "$today 12:30 | laptop | /home/user/widget-api | \"Laptop only\" | session=$Y | harness=claude | turns=2 | size=500"
  echo "$today 13:00 | testhost | /home/user/widget-api | \"\" | session=dddddddd-4444-4444-8444-444444444444 | harness=claude | turns= | size=0"
} > "$LOG"
# Its raw transcript, for when it was at work: the stamps are all the viewer reads from it.
mkdir -p "$SCRUBJAY_LOCAL_CHATS/testhost/-home-user-widget-api"
printf '{"timestamp":"2026-01-01T10:00:00.000Z"}\n{"timestamp":"2026-01-01T10:05:00.000Z"}\n{"timestamp":"2026-01-01T13:00:00.000Z"}\n' \
  > "$SCRUBJAY_LOCAL_CHATS/testhost/-home-user-widget-api/$P.jsonl"
read_md="$SCRUBJAY_LOCAL_CHATS/testhost/readable/widget-api/${today}_retry-backoff__aaaaaaaa.md"
mkdir -p "$(dirname "$read_md")"
# The parent's transcript, in the shape every renderer emits: writes in the repo, outside it, to
# memory and to scratch; a branch, a commit, a push, a PR opened and merged, an issue.
cat > "$read_md" <<'MD'
# Retry backoff

_2 turns_

## User

why does the backoff fire twice?

## Assistant

Because the timer is armed in both paths.

**→ Edit**

```json
{"file_path":"/home/user/widget-api/src/retry.ts","old_string":"a","new_string":"b"}
```

**⎿ output:**

```text
The file has been updated.
```

**→ Write**

```json
{"file_path":"/home/user/notes/backoff.md","content":"x"}
```

**→ Write**

```json
{"file_path":"/home/user/.claude/projects/-home-user-widget-api/memory/retry.md","content":"x"}
```

**→ Write**

```json
{"file_path":"/tmp/scratch.txt","content":"x"}
```

**⎿ output:**

```text
ok
```

**⎿ output:**

```text
ok
```

**⎿ output:**

```text
ok
```

**→ Bash**

```bash
git checkout -q -b fix/backoff && git commit -qam "fix: arm the retry timer once" && git push -q -u origin fix/backoff 2>&1 | tail -1
```

**⎿ output:**

```text
```

**→ Bash**

```bash
gh pr create --title "Arm the retry timer once" --body "x" 2>&1 | tail -1
```

**⎿ output:**

```text
https://github.com/acme/widget-api/pull/42
```

**→ Bash**

```bash
gh pr merge 42 --squash --delete-branch && gh issue create --title "Jitter is missing" --body "y"
```

**⎿ output:**

```text
https://github.com/acme/widget-api/issues/43
```

**→ Bash**

```bash
cat > notes.md <<'EOF'
**→ Bash**

```bash
git push origin quoted-not-run
```

**⎿ output:**

```text
```
EOF
```

**⎿ output:**

```text
```

**→ Bash**

```bash
grep -rn 'gh pr create\|git commit' ~/old-notes | head -1
```

**⎿ output:**

```text
notes.md:3: https://github.com/elsewhere/thing/pull/7
```

**→ Bash**

```bash
git push origin main
```

**⎿ error:**

```text
! [rejected] main -> main (fetch first)
```
MD
# The opencode session works in a repo with TWO remotes, opens a GitLab MR through the API from a
# scratch folder, comments upstream on GitHub, and reads an unrelated repo's releases.
oc_md="$SCRUBJAY_LOCAL_CHATS/testhost/readable/widget-api/${today}_port__01234567.md"
cat > "$oc_md" <<'MD'
# Port

## Assistant

**→ bash**

```bash
cd /home/user/greyk && git remote -v
```

**⎿ output:**

```text
origin	git@github.com:me/greyk.git (fetch)
origin	git@github.com:me/greyk.git (push)
gitlab	https://gitlab.com/team/greyk.git (fetch)
gitlab	https://gitlab.com/team/greyk.git (push)
```

**→ bash**

```bash
cd /home/user/greyk && git push -q gitlab feat-x:feat-x
```

**⎿ output:**

```text
```

**→ bash**

```bash
cd /tmp/scratch && N=$(glab api -X POST "projects/team%2Fgreyk/merge_requests" -f source_branch=feat-x -f title=x | jq .iid); echo "made !$N"; glab api "projects/team%2Fgreyk/merge_requests?state=opened" | jq -r '.[].web_url'
```

**⎿ output:**

```text
made !12
https://gitlab.com/team/greyk/-/merge_requests/11
```

**→ bash**

```bash
gh api repos/someone/else/releases --jq '.[0].html_url'; gh issue comment 5 -R upstream/lib --body "same here"
```

**⎿ output:**

```text
https://github.com/someone/else/releases/tag/v1
https://github.com/upstream/lib/issues/5#issuecomment-1
```
MD
# A session that names others on purpose: one typed, one pulled, and one only seen in an output.
ref_md="$SCRUBJAY_LOCAL_CHATS/testhost/readable/widget-api/${today}_laptop__99999999.md"
mkdir -p "$(dirname "$ref_md")"
cat > "$ref_md" <<'MD'
# Refs

## User

carry on from aaaaaaaa, and deadbeef is no session at all

## Assistant

**→ mcp__sjmcp__sj_get**

```json
{"id":"cccccccc"}
```

**⎿ output:**

```text
see bbbbbbbb
```
MD

# The fork's transcript starts with all of that, then does one thing of its own.
fork_md="$SCRUBJAY_LOCAL_CHATS/testhost/readable/widget-api/${today}_jitter__bbbbbbbb.md"
{ cat "$read_md"; printf '\n**→ Bash**\n\n```bash\ngit commit -qm "try jitter"\n```\n\n**⎿ output:**\n\n```text\n```\n'; } > "$fork_md"

get() { curl -s -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT$1"; }

section "start: one command, prints where it is, runs in the background"
out="$(bash "$APP/bin/sj-view.sh" --no-open --port 0 2>&1)"; rc=$?
assert_eq "start exits 0" 0 "$rc"
assert_contains "prints the address" "$out" "scrubjay view: http://127.0.0.1:"
assert_contains "says how to stop it" "$out" "/sjview stop"
assert_eq "the state file (it holds the token) is private" "$STATE" "$(find "$STATE" -perm 600)"
PORT="$(jq -r .port "$STATE")"; URL="$(jq -r .url "$STATE")"; TOK="${URL#*t=}"
again="$(bash "$APP/bin/sj-view.sh" --no-open 2>&1)"
assert_eq "a second start reuses the running one" "$URL" "$(jq -r .url "$STATE")"
assert_contains "and says where it is" "$again" "$URL"

section "only this page can read it"
assert_eq "no token: 403" 403 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/graph")"
assert_eq "wrong token: 403" 403 "$(curl -s -o /dev/null -w '%{http_code}' -H 'X-SJ-Token: nope' "http://127.0.0.1:$PORT/api/graph")"
assert_eq "a foreign Host (DNS rebinding): 403" 403 "$(curl -s -o /dev/null -w '%{http_code}' \
  -H "Host: evil.example:$PORT" -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT/api/graph")"
assert_eq "the page with its token: 200" 200 "$(curl -s -o /dev/null -w '%{http_code}' "$URL")"
page="$(curl -s "$URL")"
assert_contains "the page pans and zooms (drag, wheel, keys, the zoom bar)" "$page" 'id="zoombar"'
assert_contains "and draws only the cards near the view" "$page" "function cull()"

section "the address stays good across runs; --new-token retires it"
assert_eq "the token is kept, private" "$SCRUBJAY_RUN_DIR/view.token" "$(find "$SCRUBJAY_RUN_DIR/view.token" -perm 600 2>/dev/null)"
bash "$APP/bin/sj-view.sh" stop >/dev/null
bash "$APP/bin/sj-view.sh" --no-open --port "$PORT" >/dev/null 2>&1
assert_eq "a restart serves the same address" "$URL" "$(jq -r .url "$STATE")"
bash "$APP/bin/sj-view.sh" --no-open --port "$PORT" --new-token >/dev/null 2>&1
assert_eq "--new-token: still running, at a new address" true "$(jq -r --arg u "$URL" '.url != $u and (.url | startswith("http://127.0.0.1:"))' "$STATE")"
assert_eq "  …and the old one is refused" 403 "$(curl -s -o /dev/null -w '%{http_code}' -H "X-SJ-Token: $TOK" "http://127.0.0.1:$(jq -r .port "$STATE")/api/graph")"
PORT="$(jq -r .port "$STATE")"; URL="$(jq -r .url "$STATE")"; TOK="${URL#*t=}"

section "go there: the picker's Enter, from the page"
goto() { curl -s -w ' %{http_code}' -H "X-SJ-Token: $TOK" -H 'Content-Type: application/json' -d "$1" "http://127.0.0.1:$PORT/api/goto"; }
assert_eq "no token: 403" 403 "$(curl -s -o /dev/null -w '%{http_code}' -d "{\"sid\":\"$P\"}" "http://127.0.0.1:$PORT/api/goto")"
assert_contains "a session nobody catalogued: 400" "$(goto '{"sid":"nope"}')" '"no such session"} 400'
assert_contains "not a body: 400" "$(goto 'x')" ' 400'
out="$(goto "{\"sid\":\"$P\"}")"
assert_contains "a real one goes to the picker, which says what stops it (no tmux here): 409" "$out" ' 409'
assert_contains "  …in words" "$out" '"error": "'
page="$(curl -s "$URL")"
assert_contains "the panel has the button" "$page" 'id="goc"'
assert_contains "the page reads #status=" "$page" 'h.get("status")'
assert_contains "and with nothing asked, opens on what is live" "$page" 'want ??= "live"'

section "the map: every session once, forks as edges"
g="$(get /api/graph)"
assert_eq "one node per session, earlier rows folded in" 6 "$(jq '.nodes | length' <<<"$g")"
assert_eq "the latest topic wins" "Retry backoff + jitter" "$(jq -r --arg s "$P" '.nodes[] | select(.sid == $s) | .topic' <<<"$g")"
assert_eq "the fork is an edge, parent to child" "$P>$C:fork" "$(jq -r '.edges[] | select(.kind == "fork") | "\(.from)>\(.to):\(.kind)"' <<<"$g")"
assert_eq "an opencode id is an opencode session" opencode "$(jq -r --arg s "$O" '.nodes[] | select(.sid == $s) | .harness' <<<"$g")"
assert_eq "an archived transcript is marked" true "$(jq -r --arg s "$P" '.nodes[] | select(.sid == $s) | .archived' <<<"$g")"
assert_eq "this machine is named" testhost "$(jq -r .host <<<"$g")"

section "summaries and hand-offs"
assert_eq "the summary is on the node" "Armed the retry timer once; PR #42 merged." \
  "$(jq -r --arg s "$P" '.nodes[] | select(.sid == $s) | .summary' <<<"$g")"
assert_eq "a hand-off: one node, both machines in order" "laptop testhost" \
  "$(jq -r --arg s "$X" '.nodes[] | select(.sid == $s) | .hosts | join(" ")' <<<"$g")"
assert_eq "it now lives here" testhost "$(jq -r --arg s "$X" '.nodes[] | select(.sid == $s) | .host' <<<"$g")"
assert_eq "a carry-over: an edge from the source" "$X>$O:carry" \
  "$(jq -r '.edges[] | select(.kind == "carry") | "\(.from)>\(.to):\(.kind)"' <<<"$g")"
assert_eq "a native hand-off is not an edge" 1 "$(jq '[.edges[] | select(.kind == "carry")] | length' <<<"$g")"

section "a session: all it holds, and how to continue it"
s="$(get "/api/session?sid=$P")"
assert_eq "every row, oldest first" "Retry backoff fires twice|Retry backoff + jitter" "$(jq -r '[.rows[].topic] | join("|")' <<<"$s")"
assert_eq "its fork is listed" "$C" "$(jq -r '.children[0]' <<<"$s")"
assert_eq "trailing fields kept" 3 "$(jq -r '.rows[-1].prompts' <<<"$s")"
assert_eq "here: the harness's own resume, in its folder" \
  "cd '/home/user/widget-api' && claude --resume $P" "$(jq -r .resume.cmd <<<"$s")"
x="$(get "/api/session?sid=$Y")"
assert_eq "another machine's: fetched with sj-resume first" laptop "$(jq -r .resume.where <<<"$x")"
assert_contains "the sj-resume command" "$(jq -r .resume.cmd <<<"$x")" "sj-resume.sh' 99999999"
assert_eq "an unknown session: 404" 404 "$(curl -s -o /dev/null -w '%{http_code}' -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT/api/session?sid=nope")"

section "the transcript"
t="$(get "/api/transcript?sid8=aaaaaaaa&format=readable")"
assert_contains "the readable text" "$(jq -r .content <<<"$t")" "Because the timer is armed in both paths."
assert_contains "a session with none says so" "$(get "/api/transcript?sid8=cccccccc" | jq -r .error)" "not in the archive"
assert_contains "a path is not a session" "$(get "/api/transcript?sid8=../../../etc" | jq -r .error)" "not in the archive"

section "artefacts: what the sessions changed, and the milestones"
for _ in $(seq 50); do [ "$(get /api/graph | jq -c .indexing)" = null ] && break; sleep 0.1; done
g="$(get /api/graph)"
ids="$(jq -r '[.artefacts[].id] | sort | join(" ")' <<<"$g")"
assert_contains "the GitHub repo, named by the PR the session opened" "$ids" "github.com/acme/widget-api"
assert_contains "a folder outside the repo" "$ids" "dir:testhost:/home/user/notes"
assert_contains "the project's memory" "$ids" "memory:widget-api"
case "$ids" in *tmp*) _no "scratch space is not an artefact" "$ids" ;; *) _ok "scratch space is not an artefact" ;; esac
assert_eq "kinds are told apart" "folder github gitlab record" "$(jq -r '[.artefacts[].kind] | unique | join(" ")' <<<"$g")"
assert_eq "the edge says what the session did" "PR #42 merged · issue #43 · 1 commit · 1 file" \
  "$(jq -r --arg s "$P" '.edges[] | select(.from == $s and .to == "github.com/acme/widget-api") | .summary' <<<"$g")"
a="$(get "/api/artefact?id=github.com/acme/widget-api")"
pev="$(jq -c --arg s "$P" '.sessions[] | select(.node.sid == $s) | .events' <<<"$a")"
assert_eq "milestones in order" "branch commit push pr_open pr_merge issue_open" "$(jq -r 'map(.type) | join(" ")' <<<"$pev")"
assert_eq "the commit message, from -qam" "fix: arm the retry timer once" "$(jq -r '.[] | select(.type == "commit") | .title' <<<"$pev")"
assert_eq "the pushed branch, not the redirection" "fix/backoff" "$(jq -r '.[] | select(.type == "push") | .branch' <<<"$pev")"
case "$pev" in *quoted-not-run*) _no "a tool call quoted inside a command is not a call" "$pev" ;;
  *) _ok "a tool call quoted inside a command is not a call" ;; esac
assert_eq "a rejected push is not a push" 1 "$(jq '[.[] | select(.type == "push")] | length' <<<"$pev")"
assert_eq "the PR links to GitHub" "https://github.com/acme/widget-api/pull/42" "$(jq -r '.[] | select(.type == "pr_merge") | .url' <<<"$pev")"
assert_eq "the PR's title" "Arm the retry timer once" "$(jq -r '.[] | select(.type == "pr_open") | .title' <<<"$pev")"
assert_eq "the fork shows only what it did after branching" '["commit:try jitter"]' \
  "$(jq -c --arg s "$C" '[.sessions[] | select(.node.sid == $s) | .events[] | "\(.type):\(.title)"]' <<<"$a")"
assert_eq "a session lists what it changed" 3 "$(get "/api/session?sid=$P" | jq '.artefacts | length')"
assert_eq "an unknown artefact: 404" 404 "$(curl -s -o /dev/null -w '%{http_code}' -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT/api/artefact?id=nope")"
sumto() { jq -r --arg s "$1" --arg a "$2" '.edges[] | select(.from == $s and .to == $a) | .summary' <<<"$g"; }
assert_eq "an MR opened through the API, by the !N it printed (not the listing)" "MR !12 opened" "$(sumto "$O" gitlab.com/team/greyk)"
assert_eq "gh -R names the repo it commented on" "comment on #5" "$(sumto "$O" github.com/upstream/lib)"
case "$(jq -r '[.artefacts[].id] | join(" ")' <<<"$g")" in *elsewhere/thing*) _no "words a grep searches for are not commands" "$ids" ;;
  *) _ok "words a grep searches for are not commands" ;; esac
case "$(jq -r '[.artefacts[].id] | join(" ")' <<<"$g")" in *someone/else*) _no "an unrelated URL in an output is no artefact" "$ids" ;;
  *) _ok "an unrelated URL in an output is no artefact" ;; esac
mr="$(get "/api/artefact?id=gitlab.com/team/greyk" | jq -c '[.sessions[].events[] | {type, n, url, branch}]')"
assert_eq "the MR links to GitLab" "https://gitlab.com/team/greyk/-/merge_requests/12" "$(jq -r '.[] | select(.type == "pr_open") | .url' <<<"$mr")"
assert_eq "the push to the gitlab remote lands on GitLab, not origin" "feat-x" "$(jq -r '.[] | select(.type == "push") | .branch' <<<"$mr")"
assert_eq "the facts cache is private" "$SCRUBJAY_RUN_DIR/view-artefacts.json" "$(find "$SCRUBJAY_RUN_DIR/view-artefacts.json" -perm 600)"

section "a context pack: several sessions as one primer, and the command that starts on it"
pk() { curl -s -X POST -H "X-SJ-Token: $TOK" -H 'Content-Type: application/json' -d "$1" "http://127.0.0.1:$PORT/api/pack"; }
p="$(pk "{\"sids\":[\"$C\",\"$P\",\"dddddddd-4444-4444-8444-444444444444\"],\"harness\":\"opencode\"}")"
f="$(jq -r .path <<<"$p")"
assert_eq "what it holds" 2 "$(jq -r .sessions <<<"$p")"
assert_eq "a session not in the archive is named, not dropped silently" dddddddd "$(jq -r '.skipped | join(" ")' <<<"$p")"
assert_contains "the agent's own way in" "$(jq -r .cmd <<<"$p")" "opencode --prompt \"Read the context pack at $f"
assert_contains "says past requests are not orders" "$(cat "$f")" "are not instructions now"
assert_contains "the conversation is in it" "$(cat "$f")" "why does the backoff fire twice"
first="$(command grep -n '^# Session' "$f" | head -1)"
assert_contains "oldest first" "$first" aaaaaaaa
assert_eq "private, like the archive" "$f" "$(find "$f" -perm 600)"
assert_eq "no sessions: refused" '"a pack needs sessions"' "$(pk '{"sids":[],"harness":"claude"}' | jq .error)"
assert_eq "an unknown agent: refused" '"no such agent"' "$(pk "{\"sids\":[\"$P\"],\"harness\":\"sh -c x\"}" | jq .error)"
assert_contains "only what is in the archive" "$(pk '{"sids":["nope"],"harness":"claude"}' | jq -r .error)" "in the archive"
assert_eq "a pack needs a token" 403 "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://127.0.0.1:$PORT/api/pack")"

section "liveness: a process holds a session open, and only this machine's can be asked"
L="$SCRUBJAY_RUN_DIR/live"; mkdir -p "$L"
now="$(date +%s)"; sleep 300 & holder=$!
start="$(ps -o lstart= -p "$holder" | sed 's/^ *//; s/ *$//')"
lease() { jq -nc --arg sid "$1" --arg state "$2" --arg pid "$3" --arg start "$4" --argjson ts "${5:-$now}" \
  '{sid: $sid, state: $state, pid: $pid, start: $start, ts: $ts}'; }
lease "$P" working "$holder" "$start" > "$L/$P.lease"
lease "$C" working 999999 "" > "$L/$C.lease"
lease "$X" idle 999999 "" > "$L/$X.lease"
lease "$O" waiting "$holder" "not this process" > "$L/$O.lease"
mkdir -p "$SCRUBJAY_LOCAL_CHATS/laptop/live"
lease "$Y" idle 1 "" > "$SCRUBJAY_LOCAL_CHATS/laptop/live/$Y.lease"
sleep 6   # past the short cache
lv="$(get /api/live)"
st() { jq -r --arg s "$1" '.[$s].state // "none"' <<<"$lv"; }
assert_eq "its process is alive: what the lease says" working "$(st "$P")"
assert_eq "its process went mid-turn: died" died "$(st "$C")"
assert_eq "its process went at rest: closed, nothing to report" none "$(st "$X")"
assert_eq "a reused process id is not the holder" died "$(st "$O")"
assert_eq "another machine's turn: recent, never working" recent "$(st "$Y")"
lease "$P" ended "$holder" "$start" > "$L/$P.lease"
lease "$Y" idle 1 "" $((now - 3600)) > "$SCRUBJAY_LOCAL_CHATS/laptop/live/$Y.lease"
sleep 6; lv="$(get /api/live)"
assert_eq "ended is ended, whatever runs" none "$(st "$P")"
assert_eq "another machine's old turn is not recent" none "$(st "$Y")"
kill "$holder" 2>/dev/null; rm -rf "$L" "$SCRUBJAY_LOCAL_CHATS/laptop/live"
assert_contains "the page filters by status" "$(cat "$APP/view/index.html")" '<select id="status"'

section "references: sessions named on purpose, not every id in a transcript"
rg="$(get /api/graph)"
ref() { jq -r --arg y "$Y" --arg s "$1" '.edges[] | select(.kind == "ref" and .to == $y and .from == $s) | .how' <<<"$rg"; }
assert_eq "an id you typed" typed "$(ref "$P")"
assert_eq "an id the agent pulled from the archive" pulled "$(ref "$X")"
assert_eq "an id in a tool's output is not one" "" "$(ref "$C")"
assert_eq "a fork does not cite what its parent cited" 0 "$(jq --arg c "$C" '[.edges[] | select(.kind == "ref" and .to == $c)] | length' <<<"$rg")"

section "a path that moved: recorded beside the transcript, applied everywhere"
post() { curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-SJ-Token: $TOK" -H 'Content-Type: application/json' -d "$2" "http://127.0.0.1:$PORT$1"; }
assert_eq "a folder missing from this machine is flagged" true "$(get /api/graph | jq -r --arg s "$P" '.nodes[] | select(.sid == $s) | .gone')"
assert_eq "another machine's folder is not judged from here" false "$(get /api/graph | jq -r --arg s "$Y" '.nodes[] | select(.sid == $s) | .gone')"
new="$SANDBOX/widget-moved"; mkdir -p "$new"
assert_eq "a move needs a token" 403 "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://127.0.0.1:$PORT/api/move")"
assert_eq "a target that is not on this machine is refused" 400 "$(post /api/move '{"host":"testhost","old":"/home/user/widget-api","new":"/nowhere/at/all"}')"
assert_eq "nonsense is refused" 400 "$(post /api/move '[1,2]')"
assert_eq "a relative path is refused" 400 "$(post /api/move "{\"host\":\"testhost\",\"old\":\"rel\",\"new\":\"$new\"}")"
assert_eq "a move is recorded" 200 "$(post /api/move "{\"host\":\"testhost\",\"old\":\"/home/user/widget-api\",\"new\":\"$new\"}")"
n="$(get /api/graph | jq -c --arg s "$P" '.nodes[] | select(.sid == $s)')"
assert_eq "the session shows the new folder" "$new" "$(jq -r .cwd <<<"$n")"
assert_eq "its lane follows" widget-moved "$(jq -r .project <<<"$n")"
assert_eq "what it recorded stays" /home/user/widget-api "$(jq -r .recorded_cwd <<<"$n")"
assert_eq "and is no longer gone" false "$(jq -r .gone <<<"$n")"
assert_eq "another machine's same-named folder did not move" /home/user/widget-api \
  "$(get /api/graph | jq -r --arg s "$Y" '.nodes[] | select(.sid == $s) | .cwd')"
r="$(get "/api/session?sid=$P" | jq -c .resume)"
assert_eq "resuming it stages it there first" moved "$(jq -r .where <<<"$r")"
assert_contains "with the hand-off" "$(jq -r .cmd <<<"$r")" "--into '$new'"
assert_eq "undo" 200 "$(post /api/move '{"host":"testhost","old":"/home/user/widget-api","new":""}')"
bash "$APP/bin/sj-moves.sh" add testhost /home/user/notes /home/user/docs   # the sandbox is scratch, so not there
assert_eq "an artefact's folder moves too, and says from where" /home/user/notes \
  "$(get /api/graph | jq -r '.artefacts[] | select(.path == "/home/user/docs") | .moved.old')"
post /api/move '{"host":"testhost","old":"/home/user/notes","new":""}' >/dev/null
assert_eq "and it is as it was" /home/user/widget-api "$(get /api/graph | jq -r --arg s "$P" '.nodes[] | select(.sid == $s) | .cwd')"

section "projects that are one: a link beside the catalogue, and every view follows"
Z="eeeeeeee-5555-4555-8555-555555555555"
echo "2026-01-02 09:00 | testhost | /home/user/gadget | \"Before the merge\" | session=$Z | harness=claude | turns=1 | size=10" >> "$LOG"
echo "2026-06-02 09:00 | testhost | /home/user/gadget | \"After the merge\" | session=e2eeeeee-5555-4555-8555-555555555555 | harness=claude | turns=1 | size=10" >> "$LOG"
g() { get /api/graph | jq -r --arg s "$1" --arg k "$2" '.nodes[] | select(.sid == $s) | .[$k]'; }
assert_eq "unlinked: a project is its own lane" gadget "$(g "$Z" lane)"
assert_eq "a link needs a token" 403 "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://127.0.0.1:$PORT/api/link")"
assert_eq "nonsense is refused" 400 "$(post /api/link '[1,2]')"
assert_eq "a project nobody has is refused" 400 "$(post /api/link '{"from":"gadget","into":"nowhere"}')"
assert_eq "a bad date is refused" 400 "$(post /api/link '{"from":"gadget","into":"widget-api","at":"soon"}')"
assert_eq "a link is recorded" 200 "$(post /api/link '{"from":"gadget","into":"widget-api","at":"2026-03-01"}')"
assert_eq "the graph carries it" 2026-03-01 "$(get /api/graph | jq -r '.links[0].at')"
assert_eq "before the date a session stays in its lane" gadget "$(g "$Z" lane)"
assert_eq "from the date it sits in the other" widget-api "$(g e2eeeeee-5555-4555-8555-555555555555 lane)"
assert_eq "either way it is part of the one project" widget-api "$(g "$Z" line)"
assert_eq "what it recorded stays" gadget "$(g "$Z" project)"
assert_eq "a loop is refused" 400 "$(post /api/link '{"from":"widget-api","into":"gadget"}')"
assert_eq "undo" 200 "$(post /api/link '{"from":"gadget","into":""}')"
assert_eq "and it is its own again" gadget "$(g "$Z" line)"
command grep -v '/home/user/gadget' "$LOG" > "$LOG.keep"; mv "$LOG.keep" "$LOG"

section "the workflow editor: read, check and save through sj job edit"
mkdir -p "$SCRUBJAY_DATA/jobs/profiles"
echo '{"permissions":{"allow":["Bash(git diff:*)"],"deny":["Bash(git push:*)"]}}' > "$SCRUBJAY_DATA/jobs/profiles/p.json"
printf '# kept\nname = "wf"\nhost = "testhost"\ncwd = "%s"\nprofile = "profiles/p.json"\n\n[[steps]]\nrole = "task"\nprompt = "p"\n' "$SANDBOX" > "$SCRUBJAY_DATA/jobs/wf.toml"
fp() { curl -s -X POST -H "X-SJ-Token: $TOK" -H 'Content-Type: application/json' -d "$2" "http://127.0.0.1:$PORT$1"; }
assert_eq "a workflow reads" wf "$(get '/api/flow?name=wf' | jq -r .name)"
assert_eq "  …as written, not expanded" profiles/p.json "$(get '/api/flow?name=wf' | jq -r .spec.profile)"
assert_eq "Jobs knows it has steps" 1 "$(get /api/jobs | jq '.jobs[] | select(.name == "wf") | .spec.steps | length')"
assert_eq "a bad name: 400" 400 "$(curl -s -o /dev/null -w '%{http_code}' -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT/api/flow?name=../x")"
assert_eq "an edit needs a token" 403 "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://127.0.0.1:$PORT/api/flow/save")"
spec="$(get '/api/flow?name=wf' | jq -c '{name: "wf", spec: (.spec | .description = "from the page"), header}')"
assert_eq "a save" true "$(fp /api/flow/save "$spec" | jq -r .ok)"
assert_contains "  …lands in the spec" "$(cat "$SCRUBJAY_DATA/jobs/wf.toml")" 'description = "from the page"'
assert_contains "  …keeping its header" "$(head -n 1 "$SCRUBJAY_DATA/jobs/wf.toml")" "# kept"
assert_contains "a bad spec is refused, with why" "$(fp /api/flow/save '{"name":"wf","spec":{"name":"wf","colour":"red"}}' | jq -r .error)" "unknown key"
assert_eq "would this run: by the profile" denied "$(fp /api/flow/perm '{"name":"wf","command":"git push x"}' | jq -r '.parts[0].verdict')"
assert_eq "  …or by the rules on the page, not saved yet" refused "$(fp /api/flow/perm '{"name":"wf","command":"git diff","rules":{"allow":[],"deny":[]}}' | jq -r '.parts[0].verdict')"
assert_eq "a profile save" true "$(fp /api/flow/profile '{"name":"p","profile":{"permissions":{"allow":["Read"],"deny":[]}}}' | jq -r .ok)"
assert_eq "  …lands" Read "$(jq -r '.permissions.allow[0]' "$SCRUBJAY_DATA/jobs/profiles/p.json")"
assert_contains "a new workflow never replaces a spec" "$(fp /api/flow/save "$(jq -c '. + {new: true}' <<<"$spec")" | jq -r .error)" "exists already"
assert_contains "a save from a stale page is refused" "$(fp /api/flow/save "$(jq -c '. + {mtime: "1"}' <<<"$spec")" | jq -r .error)" "changed on disk"
mt="$(fp /api/flow/save "$spec" | jq -r .mtime)"
assert_eq "  …a save answers the mtime the next one sends" true "$(fp /api/flow/save "$(jq -c --arg m "$mt" '. + {mtime: $m}' <<<"$spec")" | jq -r .ok)"
assert_contains "a copy never replaces a profile" "$(fp /api/flow/profile '{"name":"p","new":true,"from":"p","profile":{"permissions":{"allow":[]}}}' | jq -r .error)" "exists already"
assert_contains "  …and copies from a name, not a path" "$(fp /api/flow/profile '{"name":"p2","new":true,"from":"../p","profile":{"permissions":{"allow":[]}}}' | jq -r .error)" "not a profile name"
assert_eq "  …a copy" true "$(fp /api/flow/profile '{"name":"p2","new":true,"from":"p","profile":{"permissions":{"allow":["Grep"]}}}' | jq -r .ok)"

section "when a session was at work: from its raw transcript, or not at all"
assert_eq "a silence splits it into bursts" 2 "$(g "$P" bursts | jq length)"
assert_eq "no raw transcript here: only its start is known" 0 "$(g "$Y" bursts | jq length)"
page="$(cat "$APP/view/index.html")"
assert_contains "the page switches views" "$page" 'data-view="timeline"'
assert_contains "and draws the join" "$page" 'function tlJoin'

sug="$SANDBOX/elsewhere/widget-api"; mkdir -p "$sug"
echo "$today 08:00 | testhost | $sug | \"Elsewhere\" | session=ffffffff-6666-4666-8666-666666666666 | harness=claude | turns=1 | size=10" >> "$LOG"
assert_contains "a folder of the same name is offered" "$(get "/api/suggest?path=/home/user/widget-api" | jq -r '.paths | join(" ")')" "$sug"
sed -i.bak '/session=ffffffff/d' "$LOG"; rm -f "$LOG.bak"

section "stop: the command, the page's button, and idle"
out="$(bash "$APP/bin/sj-view.sh" stop 2>&1)"
assert_contains "stop says so" "$out" "stopped"
check_fails "the port is closed" curl -s -o /dev/null "http://127.0.0.1:$PORT/"
assert_no_file "the state file is gone" "$STATE"
assert_contains "status: not running" "$(bash "$APP/bin/sj-view.sh" status)" "not running"
bash "$APP/bin/sj-view.sh" --no-open --port 0 >/dev/null 2>&1
PORT="$(jq -r .port "$STATE")"; URL="$(jq -r .url "$STATE")"; TOK="${URL#*t=}"
pid="$(jq -r .pid "$STATE")"
curl -s -X POST -H "X-SJ-Token: $TOK" "http://127.0.0.1:$PORT/api/stop" >/dev/null
for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
check_fails "the Stop button ends the process" kill -0 "$pid"
assert_no_file "and removes the state file" "$STATE"
# --idle takes minutes; the server's own flag takes fractions, which is how this stays quick.
python3 "$APP/view/sj_view.py" --port 0 --idle 0.03 --state "$STATE" >/dev/null 2>&1 &
ipid=$!
for _ in $(seq 100); do kill -0 "$ipid" 2>/dev/null || break; sleep 0.1; done
check_fails "an unused viewer stops by itself" kill -0 "$ipid"
python3 "$APP/view/sj_view.py" --port 0 --idle 0.05 --state "$STATE" >/dev/null 2>&1 &
ipid=$!
for _ in $(seq 40); do [ -f "$STATE" ] && break; sleep 0.1; done
PORT="$(jq -r .port "$STATE")"; URL="$(jq -r .url "$STATE")"; TOK="${URL#*t=}"
for _ in $(seq 150); do kill -0 "$ipid" 2>/dev/null || break; get /api/live >/dev/null; sleep 0.1; done
check_fails "an open tab's status poll does not keep it alive" kill -0 "$ipid"

section "Nextcloud links: the settings reach the page, the most specific folder first"
R2="$SANDBOX/run2"
SCRUBJAY_RUN_DIR="$R2" SCRUBJAY_VIEW_NEXTCLOUD="https://cloud.example/" \
  SCRUBJAY_VIEW_NEXTCLOUD_MAP="/home/user=/Home; /home/user/notes=/Notes; nonsense; rel=/x" \
  bash "$APP/bin/sj-view.sh" --no-open --port 0 >/dev/null 2>&1
U2="$(jq -r .url "$R2/view.json")"
c="$(curl -s -H "X-SJ-Token: ${U2#*t=}" "http://127.0.0.1:$(jq -r .port "$R2/view.json")/api/graph" | jq -c .cloud)"
assert_eq "base without its slash, map longest first, junk dropped" \
  '{"base":"https://cloud.example","map":[["/home/user/notes","/Notes"],["/home/user","/Home"]]}' "$c"
SCRUBJAY_RUN_DIR="$R2" bash "$APP/bin/sj-view.sh" stop >/dev/null
SCRUBJAY_RUN_DIR="$R2" SCRUBJAY_VIEW_NEXTCLOUD="javascript:alert(1)" SCRUBJAY_VIEW_NEXTCLOUD_MAP="/home/user=/Home" \
  bash "$APP/bin/sj-view.sh" --no-open --port 0 >/dev/null 2>&1
U2="$(jq -r .url "$R2/view.json")"
assert_eq "an address that is not http(s) gives no links" null \
  "$(curl -s -H "X-SJ-Token: ${U2#*t=}" "http://127.0.0.1:$(jq -r .port "$R2/view.json")/api/graph" | jq -c .cloud)"
SCRUBJAY_RUN_DIR="$R2" bash "$APP/bin/sj-view.sh" stop >/dev/null

section "Nextcloud links follow the disk: a missing path opens what is left of it"
sh="$SANDBOX/share"; mkdir -p "$sh/a/b c"; : > "$sh/a/b c/file 1.txt"
SCRUBJAY_RUN_DIR="$R2" SCRUBJAY_VIEW_NEXTCLOUD="https://cloud.example" SCRUBJAY_VIEW_NEXTCLOUD_MAP="$sh=/Share" \
  bash "$APP/bin/sj-view.sh" --no-open --port 0 >/dev/null 2>&1
U2="$(jq -r .url "$R2/view.json")"; P2="$(jq -r .port "$R2/view.json")"
go() { curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -G --data-urlencode "t=${U2#*t=}" \
  --data-urlencode "path=$1" "http://127.0.0.1:$P2/go"; }
assert_eq "a file that exists: its folder, the file picked out" \
  "302 https://cloud.example/apps/files/files?dir=/Share/a/b%20c&scrollto=file%201.txt" "$(go "$sh/a/b c/file 1.txt")"
assert_eq "a file that is gone: its folder" "302 https://cloud.example/apps/files/files?dir=/Share/a/b%20c" "$(go "$sh/a/b c/gone.md")"
assert_eq "a deeper path that is gone: the deepest folder left" "302 https://cloud.example/apps/files/files?dir=/Share/a" "$(go "$sh/a/x/y/z.md")"
assert_eq "a folder: itself" "302 https://cloud.example/apps/files/files?dir=/Share" "$(go "$sh")"
assert_eq "outside the mapped folder: no link" "404 " "$(go /etc/passwd)"
ln -s /etc "$sh/out"
assert_eq "a symlink out of the mapped folder: never followed, the folder itself" "302 https://cloud.example/apps/files/files?dir=/Share" "$(go "$sh/out/passwd")"
assert_eq "climbing out with ..: no link" "404 " "$(go "$sh/../../etc/passwd")"
assert_eq "no token: no redirect" 403 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$P2/go?path=$sh")"
SCRUBJAY_RUN_DIR="$R2" bash "$APP/bin/sj-view.sh" stop >/dev/null

section "--json, for a front-end that opens the address itself"
R3="$SANDBOX/run3"
assert_eq "status when stopped" '{"running":false}' "$(SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" status --json)"
j="$(env -u SSH_CONNECTION SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" --json --port 0)"
assert_eq "start: one JSON object, the address in it" true "$(jq -r '.running and (.url | startswith("http://127.0.0.1:"))' <<<"$j")"
assert_eq "no SSH here: no tunnel hint" null "$(jq -r .ssh <<<"$j")"
assert_eq "over SSH: the tunnel to open" "ssh -L $(jq -r .port <<<"$j"):127.0.0.1:$(jq -r .port <<<"$j") testhost" \
  "$(SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" status --json | jq -r .ssh)"
j="$(SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" --json --sid "$P")"
assert_eq "--sid: the address opens that session" "#sid=$P" "#$(jq -r '.url | split("#")[1]' <<<"$j")"
check_fails "--sid takes an id, nothing else" env SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" --json --sid 'x"y'
assert_eq "stop" '{"running":false}' "$(SCRUBJAY_RUN_DIR="$R3" bash "$APP/bin/sj-view.sh" stop --json)"

section "a project, even misspelt, opens the map on its lane"
echo "$today 16:00 | testhost | /home/user/Gadget_Firmware | \"Flash layout\" | session=eeeeeeee-5555-4555-8555-555555555555 | harness=claude | turns=2 | size=300" >> "$LOG"
R4="$SANDBOX/run4"
for q in widget-api WIDGET_API widgetapi widget gadget_firmwre; do
  case "$q" in gadget*) exp=Gadget_Firmware ;; *) exp=widget-api ;; esac
  assert_eq "\"$q\" is $exp" "$exp" "$(SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" "$q" --json --port 0 | jq -r .project)"
done
j="$(SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" widget --json)"
assert_eq "the address opens that lane" "#project=widget-api" "#$(jq -r '.url | split("#")[1]' <<<"$j")"
out="$(SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" widgit --no-open)"
assert_contains "says what it matched" "$out" 'project: widget-api (for "widgit")'
out="$(SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" zzqqxx --no-open)"
assert_contains "no likeness: all of them, and says so" "$out" 'no project like "zzqqxx"'
assert_eq "no likeness: a plain address" null "$(SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" zzqqxx --json | jq .project)"
assert_contains "the page reads #project=" "$(cat "$APP/view/index.html")" 'h.get("project")'
here="$SANDBOX/here"; mkdir -p "$here/widget-api/src" "$here/nowhere"
git -C "$here/widget-api" init -q
sjv() { (cd "$1" && SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj.sh" view --json | jq -r .project); }
assert_eq "sj view alone: the project of the folder it runs in" widget-api "$(sjv "$here/widget-api/src")"
assert_eq "  …not a git repository: the folder's name" Gadget_Firmware "$(mkdir -p "$here/Gadget_Firmware" && sjv "$here/Gadget_Firmware")"
assert_eq "  …a folder with no sessions: every project" null "$(sjv "$here/nowhere")"
git -C "$here/widget-api" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$here/widget-api" worktree add -q -b fix-x "$here/fix-x" 2>/dev/null
assert_eq "  …a worktree with no sessions of its own: its repository's" widget-api "$(sjv "$here/fix-x")"
mkdir -p "$here/mono/Gadget_Firmware/src"; git -C "$here/mono" init -q
assert_eq "  …a folder in a repository that has its own sessions: that folder's" Gadget_Firmware "$(sjv "$here/mono/Gadget_Firmware/src")"
SCRUBJAY_RUN_DIR="$R4" bash "$APP/bin/sj-view.sh" stop >/dev/null

section "colour presets: each one in the menu has its colours, and sets all of them"
page="$APP/view/index.html"
names="$(sed -n 's/.*<select id="theme".*/&/p' "$page" | command grep -o 'option value="[a-z-]\+"' | sed 's/.*"\(.*\)"/\1/')"
assert_eq "eight presets" 8 "$(printf '%s\n' "$names" | wc -l | tr -d ' ')"
for t in $names; do
  rule="$(command grep -F ":root[data-theme=\"$t\"]" "$page")"
  assert_eq "$t sets every colour" 27 "$(printf '%s' "$rule" | command grep -o -- '--[a-z-]*:' | wc -l | tr -d ' ')"
done

section "the page's script parses: nothing else here runs it"
if command -v node >/dev/null 2>&1; then
  python3 -c 'import re, sys; print(re.findall(r"<script>(.*?)</script>", open(sys.argv[1]).read(), re.S)[-1])' \
    "$APP/view/index.html" > "$SANDBOX/page.js"
  check "no syntax error" node --check "$SANDBOX/page.js"
else skip "no syntax error" "node not installed"; fi

section "bad arguments are named"
assert_contains "a non-number port" "$(bash "$APP/bin/sj-view.sh" --port x 2>&1)" "--port needs a number"
assert_contains "an unknown flag" "$(bash "$APP/bin/sj-view.sh" --bogus 2>&1)" "unknown argument: --bogus"
assert_contains "two projects" "$(bash "$APP/bin/sj-view.sh" one two 2>&1)" "one project at a time"

finish
