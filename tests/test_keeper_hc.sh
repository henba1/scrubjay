#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# bin/keepers/hc.sh — agents kept in herdr-core terminals. What must hold: a launch is a kept,
# parentless, named terminal in this folder carrying sj's labels; attaching marks the terminal as
# looked at for as long as it lasts, and a finished one is reported instead of shown; strays are the
# finished sj-* terminals nobody looks at; closing ends and removes one. Inside a terminal, the
# announcer tells hc how to bring the conversation back (OSC 7577, signed with the terminal's token,
# owned by the agent) and the agent never sees the token; sj-live.sh labels the terminal. A
# conversation already running in a kept terminal is attached to, not started a second time.
# hc is a stub that keeps terminals as JSON files and runs what it is given.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

mkdir -p "$SANDBOX/stubbin" "$SANDBOX/hc" "$CLAUDE_CONFIG_DIR/sessions"
cat > "$SANDBOX/stubbin/fakehc" <<'EOF'
#!/usr/bin/env bash
# Terminals are $SANDBOX/hc/<address>.json in `hc get`'s shape. `run` executes the program at once,
# as the terminal's root with HC_TERMINAL_ID and a token, its output in <address>.out — unless
# HC_STUB_NORUN=1, which leaves it live.
d="$SANDBOX/hc"; printf '%s\n' "$*" >> "$SANDBOX/hc.calls"
find_t() {  # an address or a name; a live one first
  [ -f "$d/$1.json" ] && { echo "$d/$1.json"; return; }
  local f best=""
  for f in "$d"/t*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r .name "$f")" = "$1" ] || continue
    best="$f"; [ "$(jq -r .state "$f")" = live ] && break
  done
  [ -n "$best" ] && echo "$best"
}
cmd="$1"; shift
case "$cmd" in
  ls)
    all=0; for a in "$@"; do [ "$a" = --all ] && all=1; done
    for f in "$d"/t*.json; do [ -f "$f" ] && cat "$f"; done |
      jq -sc --argjson all "$all" '{terminals: [.[] | select($all == 1 or .state == "live") | {address, name, state, cwd}]}' ;;
  get) f="$(find_t "$1")" && [ -n "$f" ] && cat "$f" || exit 1 ;;
  label)
    f="$(find_t "$1")" || exit 1; shift
    for kv in "$@"; do
      k="${kv%%=*}" v="${kv#*=}"
      jq -c --arg k "$k" --arg v "$v" 'if $v == "" then del(.labels[$k]) else .labels[$k] = $v end' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    done ;;
  attach) [ -n "$(find_t "$1")" ] || exit 1
    # what a viewer sees while attached: the label sj attach set
    jq -r '.labels["sj.viewer"] // "-"' "$(find_t "$1")" >> "$SANDBOX/hc.viewer" ;;
  read) echo "screen of $1${3:+ with $3 lines}" ;;
  kill) f="$(find_t "$1")" || exit 1
    jq -c '.state = "finished" | .reason = "killed" | .finished_ms = (now * 1000 | floor)' "$f" > "$f.tmp" && mv "$f.tmp" "$f" ;;
  rm) f="$(find_t "$1")" && rm -f "$f" ;;
  run)
    name="" cwd="$PWD" labels="{}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift 2 ;;
        --cwd) cwd="$2"; shift 2 ;;
        --label) labels="$(jq -c --arg k "${2%%=*}" --arg v "${2#*=}" '.[$k] = $v' <<<"$labels")"; shift 2 ;;
        --) shift; break ;;
        *) shift ;;
      esac
    done
    n=$(( $(ls "$d" | grep -c '\.json$') + 1 )); t="t$n"
    jq -nc --arg t "$t" --arg n "$name" --arg c "$cwd" --argjson l "$labels" --argjson now "$(date +%s)" \
      '{address: $t, name: $n, cwd: $c, labels: $l, state: "live", pid: 0, created_ms: ($now * 1000),
        finished_ms: null, exit_code: null, reason: null, argv: $ARGS.positional}' --args "$@" > "$d/$t.json"
    [ "${HC_STUB_NORUN:-0}" = 1 ] && exit 0
    ( cd "$cwd" && env -i PATH="$PATH" HOME="$HOME" SANDBOX="$SANDBOX" HC_TERMINAL_ID="$t" OSC7577_TOKEN=s3cret \
        FOO=stale CLAUDECODE=1 "$@" > "$d/$t.out" 2>&1 </dev/null ); rc=$?
    jq -c --argjson rc "$rc" '.state = "finished" | .reason = "exited" | .exit_code = $rc | .finished_ms = (now * 1000 | floor)' \
      "$d/$t.json" > "$d/$t.tmp" && mv "$d/$t.tmp" "$d/$t.json" ;;
esac
exit 0
EOF
chmod +x "$SANDBOX/stubbin/fakehc"
export PATH="$SANDBOX/stubbin:$PATH" SJ_HC_BIN=fakehc SCRUBJAY_KEEPER=hc
unset TMUX TMUX_PANE HC_TERMINAL_ID OSC7577_TOKEN SSH_CONNECTION SSH_TTY
. "$APP/bin/lib.sh"
sj_load_keeper
calls() { cat "$SANDBOX/hc.calls" 2>/dev/null; }
fresh() { rm -f "$SANDBOX/hc/"* "$SANDBOX/hc.calls" "$SANDBOX/hc.viewer"; }
# term <address> <name> <state> [pid] [labels-json] [finished seconds ago]
term() {
  jq -nc --arg t "$1" --arg n "$2" --arg s "$3" --argjson p "${4:-0}" --argjson l "${5:-{\}}" \
    --argjson f "${6:-0}" --argjson now "$(date +%s)" \
    '{address: $t, name: $n, state: $s, pid: $p, labels: $l, cwd: "/w", created_ms: (($now - 600) * 1000), exit_code: (if $s == "live" then null else 1 end),
      reason: (if $s == "live" then null else "exited" end), finished_ms: (if $s == "live" then null else (($now - $f) * 1000) end), argv: ["x"]}' \
    > "$SANDBOX/hc/$1.json"
}

section "what runs where"
fresh
bash -c 'sleep 30 & echo $! > "$SANDBOX/child"; wait' & root=$!
for _ in $(seq 1 20); do [ -s "$SANDBOX/child" ] && break; sleep 0.1; done
child="$(cat "$SANDBOX/child")"
term t1 sj-claude-w live "$root"
term t2 sj-claude-v live 1 '{"sj.viewer":"laptop.42"}'
term t3 sj-claude-old finished 0 '{}' 7200
assert_eq "places: live terminals, root pid, name, attached" "$root	t1	sj-claude-w	0
1	t2	sj-claude-v	1" "$(sjk_places)"
assert_eq "an agent under the root is in that terminal" "$root	t1	sj-claude-w	0" "$(sj_keeper_place_of "$child")"
sjk_has sj-claude-w && _ok "a live name is a group" || _no "a live name is a group" "not found"
sjk_has sj-claude-old && _no "a finished one is not" "found" || _ok "a finished one is not"
assert_eq "attached: while sj attach marks it" "1" "$(sjk_attached t2)"
assert_eq "not otherwise" "0" "$(sjk_attached t1)"
assert_eq "a terminal that is gone: nobody" "0" "$(sjk_attached t9)"
assert_eq "groups: created, name, attached, folder" "sj-claude-w	0	/w" "$(sjk_groups | head -n 1 | cut -f2-)"
assert_eq "names hc accepts" "sj-claude-my-project-with-a-" "$(sjk_group_name 'sj-claude-My.Project with a long name')"
assert_eq "the hint is sj's own attach" "sj attach sj-claude-w" "$(sjk_attach_hint sj-claude-w)"
kill "$child" "$root" 2>/dev/null; wait 2>/dev/null

section "strays and closing"
term t4 sj-claude-seen finished 0 '{"sj.viewer":"laptop.1"}' 9000
term t5 notours finished 0 '{}' 9000
st="$(sjk_strays "$(date +%s)")"
assert_contains "a finished sj terminal is a stray" "$st" "t3	sj-claude-old	72"
assert_contains "with how it ended" "$st" "[scrubjay] the agent ended: exited with status 1"
case "$st" in *sj-claude-seen*|*notours*|*sj-claude-w*) _no "never one looked at, not ours, or live" "$st" ;; *) _ok "never one looked at, not ours, or live" ;; esac
assert_eq "capture: the screen and its history" "screen of t1 with 10000 lines" "$(sjk_capture t1 all)"
sjk_close t1
assert_contains "close: ended" "$(calls)" "kill t1"
assert_contains "and removed" "$(calls)" "rm t1"
[ -f "$SANDBOX/hc/t1.json" ] && _no "it is gone" "still there" || _ok "it is gone"

section "starting and attaching"
fresh
mkdir -p "$SANDBOX/proj"; cd "$SANDBOX/proj" || exit 1
HC_STUB_NORUN=1 sjk_start sj-claude-proj 0 claude -- agent --x
c="$(calls | grep '^run')"
assert_contains "kept, in the background" "$c" "run --bg --keep"
assert_contains "never its starter's child, no notes typed into one" "$c" "--no-parent --no-notify"
assert_contains "named, in this folder" "$c" "--name sj-claude-proj --cwd $SANDBOX/proj"
assert_contains "labelled with harness and host" "$c" "--label sj.harness=claude --label sj.host="
assert_contains "and with a Herdr app space for its folder" "$c" "--label herdr.space=$(sjk_hc_space "$PWD")"
case "$(sjk_hc_space "/a/b/my proj")" in sj-my_proj-[0-9]*) _ok "the space id: sj-<folder>-<cksum>, no slash" ;; *) _no "the space id" "$(sjk_hc_space "/a/b/my proj")" ;; esac
ln -s "$SANDBOX/proj" "$SANDBOX/link"
assert_eq "a folder and a symlink to it: one space" "$(sjk_hc_space "$SANDBOX/proj")" "$(sjk_hc_space "$SANDBOX/link")"
[ "$(sjk_hc_space /x/proj)" != "$(sjk_hc_space /y/proj)" ] && _ok "two folders of one name: two spaces" || _no "two folders of one name: two spaces" same
assert_contains "the program after --" "$c" "-- agent --x"
: > "$SANDBOX/hc.calls"
SCRUBJAY_HC_APP=off HC_STUB_NORUN=1 sjk_start sj-claude-proj-off 0 claude -- agent
case "$(calls | grep '^run')" in *herdr.space*) _no "SCRUBJAY_HC_APP=off: no app space" "labelled" ;; *) _ok "SCRUBJAY_HC_APP=off: no app space" ;; esac
rm -f "$SANDBOX/hc/t2.json"
: > "$SANDBOX/hc.calls"
SJK_PARENT=t9 HC_STUB_NORUN=1 sjk_start sj-claude-proj-task 0 claude -- agent
case "$(calls | grep '^run')" in *herdr.space*) _no "a task under its parent: no space of its own" "labelled" ;; *) _ok "a task under its parent: no space of its own" ;; esac
assert_contains "  …the parent's child instead" "$(calls | grep '^run')" "--parent t9 --outlive-parent"
rm -f "$SANDBOX/hc/t2.json"
assert_eq "not attached" "" "$(cat "$SANDBOX/hc.viewer" 2>/dev/null)"
HC_STUB_NORUN=1 sjk_start sj-claude-proj-2 1 claude -- agent
assert_contains "attach 1: on this terminal, marked while it lasts" "$(cat "$SANDBOX/hc.viewer")" "$(sj_host)."
assert_eq "and unmarked after" "" "$(jq -r '.labels["sj.viewer"] // ""' "$SANDBOX/hc/t2.json")"
term t3 sj-claude-done finished 0 '{}' 60
out="$( (sjk_attach sj-claude-done) 2>&1)"; rc=$?
assert_eq "a finished one: not attached" "1" "$rc"
assert_contains "but reported" "$out" "'sj-claude-done' has finished (exited, status 1)"
case "$(calls)" in *"attach sj-claude-done"*) _no "nothing shown" "attached" ;; *) _ok "nothing shown" ;; esac

section "sj-keep under hc"
fresh
ex() { env SCRUBJAY_KEEP=always SJ_KEEP_ASSUME_TTY=1 "$@"; }
assert_eq "a launch goes to hc" "wrap sj-claude-proj" "$(ex bash "$APP/bin/sj-keep.sh" --explain --as claude -- claude)"
assert_eq "from inside tmux too: tmux is only where you look" "wrap sj-claude-proj" \
  "$(ex TMUX=/tmp/x,1,0 bash "$APP/bin/sj-keep.sh" --explain --as claude -- claude)"
assert_eq "inside an hc terminal: as it is" "direct: already inside hc" \
  "$(ex HC_TERMINAL_ID=t9 bash "$APP/bin/sj-keep.sh" --explain --as claude -- claude)"
cat > "$SANDBOX/stubbin/agent" <<'EOF'
#!/usr/bin/env bash
# a harness: its session hook marks the lease (pid: this process), then it works a moment
env > "$SANDBOX/agent.env"
SCRUBJAY_LIVE_PID=$$ bash "$APP/bin/sj-live.sh" mark 11111111-2222-4333-8444-555555555555 idle "$PWD"
sleep 1
EOF
chmod +x "$SANDBOX/stubbin/agent"
export APP
ex SJ_ANNOUNCE_EVERY=0.1 bash "$APP/bin/sj-keep.sh" --detach --as claude -- agent >/dev/null 2>&1
out="$(cat "$SANDBOX/hc/t1.out" 2>/dev/null)"
assert_contains "the agent got the caller's environment" "$(cat "$SANDBOX/agent.env")" "HOME=$HOME"
grep -q '^FOO=stale' "$SANDBOX/agent.env" && _no "not the core's" "FOO=stale" || _ok "not the core's"
grep -q '^CLAUDECODE=' "$SANDBOX/agent.env" && _no "nor an agent's session markers" "CLAUDECODE" || _ok "nor an agent's session markers"
grep -q '^OSC7577_TOKEN=' "$SANDBOX/agent.env" && _no "the agent never sees the token" "it does" || _ok "the agent never sees the token"
grep -q '^HC_TERMINAL_ID=t1' "$SANDBOX/agent.env" && _ok "but knows its terminal" || _no "but knows its terminal" "no HC_TERMINAL_ID"
osc="$(printf '%s' "$out" | tr -d '\033' | sed -n 's/.*]7577;\([^\\]*\)\\.*/\1/p' | head -n 1)"
[ -n "$osc" ] && _ok "the announcer said how to bring it back" || _no "the announcer said how to bring it back" "$(printf '%q' "$out")"
body="${osc%:mac=*}" mac="${osc##*:mac=}"
assert_eq "signed with the terminal's token" "$(printf '%s' "$body:s3cret" | sha256sum | cut -d' ' -f1)" "$mac"
argv="$(printf '%s\n' "$body" | sed 's/.*:argv=\([^:]*\):.*/\1/' | tr ',' '\n' | while read -r w; do printf '%s ' "$(printf '%s' "$w" | base64 -d)"; done)"
assert_eq "resuming this conversation through sj-keep" "bash $APP/bin/sj-keep.sh --inner - --as claude -- claude --resume 11111111-2222-4333-8444-555555555555 " "$argv"
case "$body" in pid=[0-9]*) _ok "owned by the agent's process" ;; *) _no "owned by the agent's process" "$body" ;; esac
for _ in $(seq 1 20); do grep -q 'sj.sid=' "$SANDBOX/hc.calls" && break; sleep 0.1; done
assert_contains "sj-live labels the terminal" "$(calls)" "label t1 sj.sid=11111111-2222-4333-8444-555555555555 sj.state=idle"

section "one copy of a conversation"
fresh
S=99999999-1111-4222-8333-444444444444
bash -c 'sleep 30 & echo $! > "$SANDBOX/child"; wait' & root=$!
rm -f "$SANDBOX/child"; for _ in $(seq 1 20); do [ -s "$SANDBOX/child" ] && break; sleep 0.1; done
child="$(cat "$SANDBOX/child")"
jq -nc --arg s "$S" --argjson p "$child" --argjson t "$(( $(date +%s) * 1000 ))" \
  '{sessionId: $s, pid: $p, status: "idle", statusUpdatedAt: $t, cwd: "/w"}' > "$CLAUDE_CONFIG_DIR/sessions/$child.json"
term t1 sj-claude-w live "$root"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/-w"; echo '{}' > "$CLAUDE_CONFIG_DIR/projects/-w/$S.jsonl"
out="$(SCRUBJAY_CLAUDE_BIN=false bash "$APP/bin/sj-claude-resume.sh" "${S:0:8}" 2>&1)"
assert_contains "claude resume of a live one: says where" "$out" "still running here, in 'sj-claude-w'"
assert_contains "and attaches instead" "$(calls)" "attach sj-claude-w"
fresh; term t1 sj-claude-w live "$root"
out="$(SJ_ASSUME_TTY=0 bash "$APP/bin/sj.sh" resume "${S:0:8}" 2>&1)"
assert_contains "sj resume: the same" "$out" "in hc session 'sj-claude-w'"
assert_contains "attaching" "$(calls)" "attach sj-claude-w"
kill "$child" "$root" 2>/dev/null; wait 2>/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/"*.json

section "every hc call leaves the agent's session behind: a core it starts would hand it to every terminal"
printf '#!/usr/bin/env bash\nenv | grep -E "^(CLAUDECODE|CLAUDE_PID|CLAUDE_CODE_SESSION_ID|CLAUDE_CODE_MESSAGING_SOCKET|CLAUDE_CONFIG_DIR|KEEP_ME)=" | cut -d= -f1 | sort | paste -sd " " -\n' > "$SANDBOX/stubbin/envhc"
chmod +x "$SANDBOX/stubbin/envhc"
assert_eq "agent variables stripped, the rest kept" "CLAUDE_CONFIG_DIR KEEP_ME" \
  "$(CLAUDECODE=1 CLAUDE_PID=7 CLAUDE_CODE_SESSION_ID=s CLAUDE_CODE_MESSAGING_SOCKET=/x KEEP_ME=1 SJ_HC_BIN="$SANDBOX/stubbin/envhc" sj_hc ls)"

section "a core hc starts gets the login shell, not cron's /bin/sh"
printf '#!/usr/bin/env bash\nprintf %%s "$SHELL"\n' > "$SANDBOX/stubbin/shellhc"
chmod +x "$SANDBOX/stubbin/shellhc"
want="$(sj_login_shell)"
if command -v getent >/dev/null 2>&1; then
  assert_eq "login shell from passwd" "$(getent passwd "$(id -un)" | cut -d: -f7)" "$want"
fi
assert_eq "SHELL=/bin/sh replaced" "$want" "$(SHELL=/bin/sh SJ_HC_BIN="$SANDBOX/stubbin/shellhc" sj_hc ls)"

finish
