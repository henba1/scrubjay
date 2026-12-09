#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# sj ctl / sj stop (bin/sj.sh, bin/sj-reap.sh stop): agents steering agents. What must hold: an agent
# is addressed by its session id, never by pane; a send goes only through hc's idle guard and never
# with --force; an agent never sends to, interrupts or stops itself; tmux refuses to send at all;
# stop is the reaper's (screen saved, published, stopped) and refuses a working or attached agent;
# and nothing offers to answer a permission prompt. hc is a stub; the agent is a sleeping process.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

mkdir -p "$SANDBOX/stubbin" "$SANDBOX/hc" "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/-w"
cat > "$SANDBOX/stubbin/fakehc" <<'EOF'
#!/usr/bin/env bash
# One terminal, t1 (sj-claude-w), in $SANDBOX/hc/t1.json. FAKE_HC_STATE: what send's guard sees.
d="$SANDBOX/hc"; printf '%s\n' "$*" >> "$SANDBOX/hc.calls"
cmd="$1"; shift
case "$cmd" in
  ls) jq -sc '{terminals: [.[] | select(.state == "live") | {address, name, state}]}' "$d"/t*.json 2>/dev/null ;;
  get) case "$1" in t1|sj-claude-w) jq -c --arg st "${FAKE_HC_STATE:-idle}" '.status = {state: $st}' "$d/t1.json" ;; *) exit 1 ;; esac ;;
  label) : ;;
  read) echo "screen line 1"; echo "screen line 2"; echo "screen line 3" ;;
  send)   # hc's own guard: never into a blocked terminal without --force
    case "${FAKE_HC_STATE:-idle}" in
      idle|done) echo '{"sent": true}' ;;
      *) echo "{\"kind\": \"${FAKE_HC_STATE}\", \"hint\": \"--force\"}"; exit 9 ;;
    esac ;;
  wait) echo '{"status": {"state": "idle"}}' ;;
  interrupt) echo '{"effect": "stopped"}' ;;
  kill) jq -c '.state = "finished"' "$d/t1.json" > "$d/t1.tmp" && mv "$d/t1.tmp" "$d/t1.json" ;;
  rm) rm -f "$d/t1.json" ;;
esac
exit 0
EOF
chmod +x "$SANDBOX/stubbin/fakehc"
export PATH="$SANDBOX/stubbin:$PATH" SJ_HC_BIN=fakehc SCRUBJAY_KEEPER=hc SCRUBJAY_REAP_TERM_WAIT=2
export SJ_REAP_PUBLISH="$SANDBOX/stubbin/publish"
printf '#!/usr/bin/env bash\necho "$@" >> "$SANDBOX/published"\n' > "$SANDBOX/stubbin/publish"; chmod +x "$SANDBOX/stubbin/publish"
unset TMUX TMUX_PANE HC_TERMINAL_ID CLAUDE_CODE_SESSION_ID SCRUBJAY_SESSION_ID
SJ="$APP/bin/sj.sh"
S=77777777-1111-4222-8333-444444444444
calls() { cat "$SANDBOX/hc.calls" 2>/dev/null; }

# agent <status> [viewer] — a live agent: a root (the terminal's) with the agent under it, registered
agent() {
  rm -f "$SANDBOX/child" "$SANDBOX/hc.calls"
  bash -c 'sleep 60 & echo $! > "$SANDBOX/child"; wait' & root=$!
  for _ in $(seq 1 30); do [ -s "$SANDBOX/child" ] && break; sleep 0.1; done
  child="$(cat "$SANDBOX/child")"
  jq -nc --arg s "$S" --argjson p "$child" --arg st "$1" --argjson t "$(( $(date +%s) * 1000 - 600000 ))" \
    '{sessionId: $s, pid: $p, status: $st, statusUpdatedAt: $t, cwd: "/w"}' > "$CLAUDE_CONFIG_DIR/sessions/$child.json"
  jq -nc --argjson p "$root" --arg v "${2:-}" \
    '{address: "t1", name: "sj-claude-w", state: "live", pid: $p, cwd: "/w", created_ms: 0,
      labels: (if $v == "" then {} else {"sj.viewer": $v} end)}' > "$SANDBOX/hc/t1.json"
  echo '{"type":"user","message":{"content":"hi"}}' > "$CLAUDE_CONFIG_DIR/projects/-w/$S.jsonl"
}
gone() { kill "$child" "$root" 2>/dev/null; wait "$root" 2>/dev/null; rm -f "$CLAUDE_CONFIG_DIR/sessions/"*.json; }

section "ls: this machine's live agents, by session id"
agent idle
out="$(bash "$SJ" ctl ls)"
assert_contains "its short id, state and terminal" "$out" "77777777"
assert_contains "  …kept in" "$out" "sj-claude-w"

section "read and wait, by id"
assert_contains "read: its screen" "$(bash "$SJ" ctl read 7777)" "screen line 3"
assert_eq "read --lines: the last N lines" "screen line 2
screen line 3" "$(bash "$SJ" ctl read 7777 --lines 2)"
assert_contains "wait: hc's wait on its terminal" "$(bash "$SJ" ctl wait 7777 --timeout 5)" '"idle"'
assert_contains "  …with the timeout" "$(calls)" "wait sj-claude-w --timeout 5 --json"
check_fails "an id nobody knows" bash "$SJ" ctl read zzzzzzzz

section "send: only into an agent at its prompt, never with --force"
: > "$SANDBOX/hc.calls"
check "an idle agent takes it" bash "$SJ" ctl send 7777 -- "run the tests"
assert_contains "  …typed by hc, its own blocked-guard on" "$(calls)" "send --json sj-claude-w run the tests"
check "an agent whose turn just ended (hc: done) takes it too" env FAKE_HC_STATE=done bash "$SJ" ctl send 7777 -- "next"
: > "$SANDBOX/hc.calls"
FAKE_HC_STATE=working bash "$SJ" ctl send 7777 -- "x" >/dev/null 2>&1
check "a working agent: nothing is typed" bash -c '! grep -q "^send" "$1"' _ "$SANDBOX/hc.calls"
check "  …and never --force" bash -c '! grep -q -- --force "$1"' _ "$SANDBOX/hc.calls"
out="$(FAKE_HC_STATE=blocked bash "$SJ" ctl send 7777 -- "yes" 2>&1)"; rc=$?
assert_eq "an agent at a permission prompt: refused, exit 9" "9" "$rc"
assert_contains "  …and says so" "$out" "not idle at its prompt: not sent"
: > "$SANDBOX/hc.calls"
bash "$SJ" ctl send 7777 --wait 60 -- "go" >/dev/null 2>&1
assert_contains "--wait: until the turn it started ends" "$(calls)" "send --wait --timeout 60 --json sj-claude-w go"
check_fails "nothing to send" bash "$SJ" ctl send 7777 --
out="$(CLAUDE_CODE_SESSION_ID=$S bash "$SJ" ctl send 7777 -- hi 2>&1)"; rc=$?
assert_eq "never to itself" "2" "$rc"
assert_contains "  …and says so" "$out" "does not send to itself"
assert_contains "interrupt: its stop key" "$(bash "$SJ" ctl interrupt 7777)" "stopped"

section "under tmux: no send, no interrupt"
out="$(SCRUBJAY_KEEPER=tmux bash -c '. "$1/bin/lib.sh"; sj_load_keeper; sjk_send %1 hi; echo "rc=$?"' _ "$APP" 2>&1)"
assert_contains "tmux cannot guard a send: refused" "$out" "needs SCRUBJAY_KEEPER=hc"
assert_contains "  …exit 3" "$out" "rc=3"
assert_contains "nor an interrupt" "$(SCRUBJAY_KEEPER=tmux bash -c '. "$1/bin/lib.sh"; sj_load_keeper; sjk_interrupt %1; echo "rc=$?"' _ "$APP" 2>&1)" "rc=3"

section "stop: the reaper's way, never a working or attached agent"
gone; agent busy
out="$(bash "$SJ" stop 7777 2>&1)"; rc=$?
assert_eq "a working agent: refused" "1" "$rc"
assert_contains "  …and says why" "$out" "is working or was just attached"
check "  …and it still runs" kill -0 "$child"
gone; agent idle "testhost.4242"
out="$(bash "$SJ" stop 7777 2>&1)"
assert_contains "an attached one: refused" "$out" "has someone attached"
out="$(CLAUDE_CODE_SESSION_ID=$S bash "$SJ" stop 7777 2>&1)"
assert_contains "never itself" "$out" "that is this agent"
gone; agent idle
out="$(bash "$SJ" ctl stop 7777 2>&1)"
assert_contains "an idle, detached one: stopped" "$out" "stopped 77777777 (sj-claude-w)"
assert_contains "  …with the way back" "$out" "claude --resume $S"
for _ in $(seq 1 20); do kill -0 "$child" 2>/dev/null || break; sleep 0.2; done
check "  …its process is gone" bash -c '! kill -0 "$1" 2>/dev/null' _ "$child"
assert_contains "  …published first" "$(cat "$SANDBOX/published" 2>/dev/null)" "$S"
check "  …its screen saved beside the transcript" bash -c 'ls "$1"/reaped-*.txt >/dev/null 2>&1' _ "$CLAUDE_CONFIG_DIR/projects/-w/$S"
assert_contains "  …its terminal closed" "$(calls)" "kill t1"
assert_contains "  …and the reap log says so" "$(cat "$(bash -c '. "$1/bin/lib.sh"; sj_progress_dir' _ "$APP")/reap.log" 2>/dev/null)" "stopped with sj stop"
gone

section "run: a task agent by default"
RUN="$(bash -c '. "$1/bin/lib.sh"; sj_progress_dir' _ "$APP")"
mkdir -p "$SANDBOX/proj"
: > "$SANDBOX/hc.calls"
out="$(bash "$SJ" ctl run --help 2>&1)"; rc=$?
assert_eq "an unknown flag: refused" "2" "$rc"
assert_contains "  …and says so" "$out" "unknown flag '--help'"
check "  …nothing started" bash -c '! grep -q "^run" "$1"' _ "$SANDBOX/hc.calls"
out="$(cd "$SANDBOX/proj" && CLAUDE_CODE_SESSION_ID=$S bash "$SJ" ctl run -- "check the readme" 2>&1)"
assert_contains "started, as a task" "$out" "started sj-claude-proj in"
assert_contains "  …said so" "$out" "a task agent"
f="$RUN/tasks/sj-claude-proj"
assert_contains "  …its record names its starter" "$(cat "$f" 2>/dev/null)" "parent=$S"
assert_contains "  …and counts its prompts from zero" "$(cat "$f" 2>/dev/null)" "sent=0"
assert_contains "outside hc: no parent terminal" "$(calls | grep '^run')" "--no-parent"
assert_contains "  …launched with its own session id, recorded" "$(calls | grep '^run')" "--session-id $(sed -n 's/^sid=//p' "$f")"
: > "$SANDBOX/hc.calls"; rm -rf "$RUN/tasks"
out="$(cd "$SANDBOX/proj" && HC_TERMINAL_ID=t9 bash "$SJ" ctl run -- "x" 2>&1)"
assert_contains "inside hc: the caller's child, outliving it" "$(calls | grep '^run')" "--parent t9 --outlive-parent"
assert_contains "  …shown under its tab in Herdr" "$out" "under this terminal in Herdr"
: > "$SANDBOX/hc.calls"; rm -rf "$RUN/tasks"
out="$(cd "$SANDBOX/proj" && HC_TERMINAL_ID=t9 bash "$SJ" ctl run --keep -- "x" 2>&1)"
assert_no_file "--keep: no task record" "$RUN/tasks/sj-claude-proj"
assert_contains "  …and nobody's child" "$(calls | grep '^run')" "--no-parent"
: > "$SANDBOX/hc.calls"; rm -rf "$RUN/tasks"
out="$(cd "$SANDBOX/proj" && bash "$SJ" ctl run --model claude-haiku-5-5 -- "x" 2>&1)"
assert_contains "--model: on the agent's command line" "$(calls | grep '^run')" "--model claude-haiku-5-5 x"
echo '{}' > "$SANDBOX/prof.json"
: > "$SANDBOX/hc.calls"; rm -rf "$RUN/tasks"
out="$(cd "$SANDBOX/proj" && bash "$SJ" ctl run --settings ../prof.json --permission-mode dontAsk -- "x" 2>&1)"
assert_contains "--settings, --permission-mode: on its command line, the path absolute" "$(calls | grep '^run')" "--settings $SANDBOX/prof.json --permission-mode dontAsk x"
check_fails "--settings with no such file: refused" bash -c 'cd "$1" && bash "$2" ctl run --settings nope.json -- x' _ "$SANDBOX/proj" "$SJ"
check_fails "--permission-mode bypassPermissions: refused" bash -c 'cd "$1" && bash "$2" ctl run --permission-mode bypassPermissions -- x' _ "$SANDBOX/proj" "$SJ"
check_fails "--model without a name: refused" bash -c 'cd "$1" && bash "$2" ctl run --model "" -- x' _ "$SANDBOX/proj" "$SJ"
rm -rf "$RUN/tasks"
check_fails "--worktree outside a repository" bash -c 'cd "$1" && bash "$2" ctl run --worktree -- x' _ "$SANDBOX/proj" "$SJ"
R="$SANDBOX/repo"; git init -q -b main "$R" && git -C "$R" -c user.name=t -c user.email=t@x commit -q --allow-empty -m base
out="$(cd "$R" && bash "$SJ" ctl run --worktree -- "x" 2>&1)"
wt="$(ls -d "$R"-task-* 2>/dev/null | head -1)"
check "--worktree: a new worktree beside the repo" test -d "$wt/.git" -o -f "$wt/.git"
assert_contains "  …on its own branch" "$(git -C "$wt" branch --show-current 2>/dev/null)" "sj/task-"
g="$(ls "$RUN/tasks" | head -1)"
assert_contains "  …recorded with the task" "$(cat "$RUN/tasks/$g" 2>/dev/null)" "worktree=$wt"
check_fails "--worktree with --keep: refused" bash -c 'cd "$1" && bash "$2" ctl run --worktree --keep -- x' _ "$R" "$SJ"
rm -rf "$RUN/tasks"

gone; agent idle
mkdir -p "$RUN/tasks"; printf 'started=%s\nparent=%s\nsent=0\n' "$(date +%s)" "$S" > "$RUN/tasks/sj-claude-w"
bash "$SJ" ctl send 7777 -- "and the tests" >/dev/null 2>&1
assert_eq "a send to a task is counted" "1" "$(bash -c '. "$1/bin/lib.sh"; sj_task_get sj-claude-w sent' _ "$APP")"
jq -c '.turn = 4' "$SANDBOX/hc/t1.json" > "$SANDBOX/hc/t1.tmp" && mv "$SANDBOX/hc/t1.tmp" "$SANDBOX/hc/t1.json"
out="$(bash "$APP/bin/sj-reap.sh" ls 2>&1)"
assert_file "4 turns, 2 from its starter: a person took it over" "$RUN/tasks/sj-claude-w.adopted"
assert_no_file "  …it is no task any more" "$RUN/tasks/sj-claude-w"
assert_contains "  …and the reap log says so" "$(cat "$RUN/reap.log" 2>/dev/null)" "a person took it over"
gone; rm -rf "$RUN/tasks"

section "claim: a branch before a push"
O="$SANDBOX/origin.git"; C="$SANDBOX/clone"; T=88888888-1111-4222-8333-444444444444
git init -q --bare -b main "$O"
git clone -q "$O" "$C" 2>/dev/null
git -C "$C" -c user.name=t -c user.email=t@x commit -q --allow-empty -m base && git -C "$C" push -q origin main 2>/dev/null
printf '#!/usr/bin/env bash\ncat "$SANDBOX/gh.out" 2>/dev/null; exit "$(cat "$SANDBOX/gh.rc" 2>/dev/null || echo 0)"\n' > "$SANDBOX/stubbin/fakegh"
chmod +x "$SANDBOX/stubbin/fakegh"; export SJ_CTL_GH=fakegh
mkdir -p "$RUN/tasks"; printf 'sid=%s\nbranch=sj/task-1\n' "$T" > "$RUN/tasks/sj-claude-clone"
claim() { (cd "$C" && CLAUDE_CODE_SESSION_ID="${WHO:-$T}" bash "$SJ" ctl claim "$@" 2>&1); }
check_fails "outside a repository: refused" bash -c 'cd "$1" && bash "$2" ctl claim feat/x' _ "$SANDBOX/proj" "$SJ"
out="$(claim feat/row)"; rc=$?
assert_eq "a new branch: free" "0" "$rc"
assert_contains "  …claimed in the task's record" "$(cat "$RUN/tasks/sj-claude-clone")" "claim="
assert_contains "  …for that branch" "$(cat "$RUN/tasks/sj-claude-clone")" "|feat/row"
git -C "$C" push -q origin HEAD:refs/heads/feat/row 2>/dev/null
echo "open pull request #7 by me: https://github.com/acme/w/pull/7" > "$SANDBOX/gh.out"
out="$(claim feat/row)"; rc=$?
assert_eq "pushed, with its pull request: still the task's own" "0" "$rc"
out="$(WHO=99999999-1111-4222-8333-444444444444 claim feat/row)"; rc=$?
assert_eq "another agent: owned" "5" "$rc"
assert_contains "  …it is on origin" "$out" "it is on origin"
assert_contains "  …with its pull request" "$out" "#7 by me"
out="$(claim main)"; rc=$?
assert_eq "main: owned" "5" "$rc"
out="$(claim sj/task-1)"; rc=$?
assert_eq "the task's own worktree branch: free" "0" "$rc"
rm -f "$SANDBOX/gh.out"; echo 1 > "$SANDBOX/gh.rc"
out="$(claim feat/new)"; rc=$?
assert_eq "gh cannot answer: owned, not guessed" "5" "$rc"
assert_contains "  …and says so" "$out" "could not list its open pull requests"
rm -f "$SANDBOX/gh.rc"
check_fails "not a branch name: refused" bash -c 'cd "$1" && bash "$2" ctl claim "a..b"' _ "$C" "$SJ"
# a live agent with a checkout of the same repository on the branch
agent idle
git -C "$C" worktree add -q -b feat/busy "$SANDBOX/busy" 2>/dev/null
f="$(ls "$CLAUDE_CONFIG_DIR"/sessions/*.json | head -1)"
jq -c --arg c "$SANDBOX/busy" '.cwd = $c' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
jq -c --arg c "$SANDBOX/busy" '.cwd = $c' "$SANDBOX/hc/t1.json" > "$SANDBOX/hc/t1.tmp" && mv "$SANDBOX/hc/t1.tmp" "$SANDBOX/hc/t1.json"
out="$(claim feat/busy)"; rc=$?
assert_eq "another live agent is on it: owned" "5" "$rc"
assert_contains "  …named" "$out" "agent 77777777"
printf 'sid=%s\nclaim=%s|feat/other\n' "$S" "$O" > "$RUN/tasks/sj-claude-busy"
out="$(claim feat/other)"; rc=$?
assert_eq "another live task claimed it: owned" "5" "$rc"
assert_contains "  …named" "$out" "task agent 77777777"
gone; rm -rf "$RUN/tasks"

section "nothing answers a permission prompt"
check "no keys, no --force, anywhere in sj ctl" bash -c '! sed -n "/^cmd_ctl()/,/^}/p" "$1" | grep -qE "keys|--force"' _ "$SJ"
assert_contains "help names what is not offered" "$(bash "$SJ" ctl help)" "Not offered, on purpose: answering a permission prompt"

finish
