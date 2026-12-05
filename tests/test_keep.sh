#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# bin/sj-keep.sh — an interactive agent runs inside tmux so the terminal closing doesn't kill it.
# What must hold: only interactive TUI launches are wrapped (never -p, --bg, serve, exec,
# --version …); it is off unless configured; it never wraps inside tmux or without a terminal; a
# missing tmux runs the command anyway; the caller's environment reaches the agent even when the tmux
# server's is different; the environment file is private and gone once read; a resume offers the
# agent still running detached in this folder instead of starting a second copy of it.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

KEEP="$APP/bin/sj-keep.sh"
unset TMUX TMUX_PANE SSH_CONNECTION SSH_TTY SCRUBJAY_KEEP

# A stub tmux: sessions are lines in a file. new-session runs the command the way a long-running
# server would — in a STALE environment (env -i plus a different FOO), with TMUX set.
mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/faketmux" <<'EOF'
#!/usr/bin/env bash
db="$SANDBOX/tmux.sessions"; touch "$db"
case "$1" in
  has-session) grep -qx "${3#=}" "$db" ;;
  list-sessions)
    # the resume offer asks for created/name/state/path; ls for name/state/path. Created = line
    # number, path from tmux.paths ("name<TAB>path", default /w), attached if in tmux.attached.
    i=0
    while read -r n; do
      i=$((i + 1)); st=detached; grep -qx "$n" "$SANDBOX/tmux.attached" 2>/dev/null && st=attached
      case "$3" in *'session_attached,1,0'*) [ "$st" = attached ] && st=1 || st=0 ;; esac
      p="$(awk -F '\t' -v n="$n" '$1 == n {print $2}' "$SANDBOX/tmux.paths" 2>/dev/null)"; p="${p:-/w}"
      case "$3" in
        *session_created*) printf '%s\t%s\t%s\t%s\n' "$i" "$n" "$st" "$p" ;;
        *)                 printf '%s\t%s\t%s\n' "$n" "$st" "$p" ;;
      esac
    done < "$db" ;;
  attach-session) printf '%s\n' "$3" >> "$SANDBOX/tmux.attach" ;;
  new-session)
    shift; name="" dir=""
    while [ $# -gt 0 ]; do case "$1" in -s) name="$2"; shift 2 ;; -c) dir="$2"; shift 2 ;; -d) echo detached >> "$SANDBOX/tmux.detached"; shift ;; *) break ;; esac; done
    printf '%s\n' "$name" >> "$SANDBOX/tmux.new"
    printf '%s\n' "$name" >> "$db"      # detached: it is still running afterwards
    # $3 is the env file (SELF --inner <file> -- cmd …)
    ls -l "$3" | cut -c1-10 > "$SANDBOX/envfile.mode"
    cd "$dir" && env -i PATH=/usr/bin:/bin HOME=/stale FOO=stale TMUX=/tmp/fake,1,0 TMUX_PANE=%0 SANDBOX="$SANDBOX" "$@" </dev/null
    ;;
esac
EOF
cat > "$SANDBOX/stubbin/agent" <<'EOF'
#!/usr/bin/env bash
printf 'args=%s FOO=%s HOME=%s TMUX=%s pwd=%s\n' "$*" "${FOO:-}" "$HOME" "${TMUX:-}" "$PWD" >> "$SANDBOX/agent.calls"
exit "${AGENT_RC:-0}"
EOF
chmod +x "$SANDBOX/stubbin/faketmux" "$SANDBOX/stubbin/agent"
export PATH="$SANDBOX/stubbin:$PATH" SJ_KEEP_TMUX=faketmux

work="$SANDBOX/my.project"; mkdir -p "$work"; cd "$work" || exit 1

# ex [env…] -- <sj-keep args> : the decision, as a terminal user over SSH would get it
ex() { env SCRUBJAY_KEEP=ssh SSH_CONNECTION="1 2 3 4" SJ_KEEP_ASSUME_TTY=1 "$@"; }
dec() { ex bash "$KEEP" --explain "$@"; }

section "when it wraps at all"
assert_eq "off by default" "direct: SCRUBJAY_KEEP is off" "$(SJ_KEEP_ASSUME_TTY=1 bash "$KEEP" --explain --as claude -- claude)"
# shellcheck disable=SC2016  # written verbatim, expands when the config is sourced
mkdir -p "$HOME/.config/scrubjay"; echo ': "${SCRUBJAY_KEEP:=always}"' > "$HOME/.config/scrubjay/config"
assert_eq "the config file turns it on" "wrap sj-claude-my-project" "$(SJ_KEEP_ASSUME_TTY=1 bash "$KEEP" --explain --as claude -- claude)"
rm "$HOME/.config/scrubjay/config"
assert_eq "ssh mode, local shell" "direct: not an SSH session" "$(SCRUBJAY_KEEP=ssh SJ_KEEP_ASSUME_TTY=1 bash "$KEEP" --explain -- agent)"
assert_eq "ssh mode, over SSH" "wrap sj-agent-my-project" "$(dec -- agent)"
assert_eq "already inside tmux" "direct: already inside tmux" "$(TMUX=x dec -- agent)"
assert_eq "no terminal" "direct: not a terminal" "$(ex SJ_KEEP_ASSUME_TTY=0 bash "$KEEP" --explain -- agent </dev/null)"
assert_eq "no tmux" "direct: tmux is not installed" "$(SJ_KEEP_TMUX=sj-no-such-tmux dec -- agent)"
assert_eq "a bad mode is off" "direct: SCRUBJAY_KEEP='yes' is not off|ssh|always" "$(SCRUBJAY_KEEP=yes SJ_KEEP_ASSUME_TTY=1 bash "$KEEP" --explain -- agent)"

# The real terminal check, no SJ_KEEP_ASSUME_TTY: util-linux `script` gives the command a pty.
if script --version 2>/dev/null | grep -q util-linux; then
  out="$(SCRUBJAY_KEEP=always script -qfc "bash '$KEEP' --explain -- agent" /dev/null < <(echo) 2>&1 | tr -d '\r')"
  assert_contains "a real terminal is seen as one" "$out" "wrap sj-agent-my-project"
else
  skip "a real terminal is seen as one" "util-linux script not installed"
fi

section "only interactive launches of a harness"
for a in "claude" "claude fix the retry" "claude --model opus" "claude -c" "claude --remote-control" \
         "opencode" "opencode -c" "opencode ." "codex" "codex resume" "codex --full-auto"; do
  read -r h rest <<<"$a"
  # shellcheck disable=SC2086
  assert_contains "wraps: $a" "$(dec --as "$h" -- $a)" "wrap"
done
for a in "claude -p hi" "claude --print hi" "claude --bg task" "claude --version" "claude -h" "claude mcp list" \
         "claude agents" "claude attach x" "claude update" "opencode serve" "opencode run hi" "opencode attach u" \
         "opencode export" "codex exec hi" "codex login" "codex --version"; do
  read -r h rest <<<"$a"
  # shellcheck disable=SC2086
  assert_contains "direct: $a" "$(dec --as "$h" -- $a)" "direct: not an interactive"
done
assert_eq "--force wraps whatever the arguments" "wrap sj-claude-my-project" "$(dec --as claude --force -- claude -p x)"
assert_eq "a prompt-shaped codex argument wraps" "wrap sj-codex-my-project" "$(dec --as codex -- codex 'fix the build')"

section "session names"
printf 'sj-agent-my-project\nsj-agent-my-project-2\n' > "$SANDBOX/tmux.sessions"
assert_eq "a taken name gets the next number" "wrap sj-agent-my-project-3" "$(dec -- agent)"
: > "$SANDBOX/tmux.sessions"
assert_eq "/ is root" "wrap sj-agent-root" "$(cd / && dec -- agent)"

section "running it"
: > "$SANDBOX/agent.calls"; rm -f "$SANDBOX/tmux.new"
FOO="caller's" ex bash "$KEEP" --as claude -- agent --model opus 2>"$SANDBOX/err"
assert_eq "started a session, named for the harness" "sj-claude-my-project" "$(cat "$SANDBOX/tmux.new" 2>/dev/null)"
got="$(cat "$SANDBOX/agent.calls")"
assert_contains "the agent got its arguments" "$got" "args=--model opus"
assert_contains "the caller's environment, not the server's" "$got" "FOO=caller's HOME=$HOME"
assert_contains "but tmux's own TMUX kept" "$got" "TMUX=/tmp/fake,1,0"
assert_contains "in the caller's folder" "$got" "pwd=$work"
assert_eq "the environment file is private" "-rw-------" "$(cat "$SANDBOX/envfile.mode")"
left="$(find "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}" -maxdepth 1 -name 'sj-keep.*' -newer "$SANDBOX/envfile.mode" 2>/dev/null)"
assert_eq "and gone once read" "" "$left"

: > "$SANDBOX/agent.calls"; : > "$SANDBOX/tmux.sessions"
out="$(AGENT_RC=3 ex bash "$KEEP" -- agent 2>&1)"
assert_eq "a failed start is still run" "1" "$(wc -l < "$SANDBOX/agent.calls" | tr -d ' ')"

printf 'sj-agent-my-project\n' > "$SANDBOX/tmux.sessions"
out="$(ex bash "$KEEP" -- agent 2>&1)"
assert_contains "after detaching, says how to reattach" "$out" "tmux attach -t sj-agent-my-project-2"
: > "$SANDBOX/tmux.sessions"

: > "$SANDBOX/agent.calls"
out="$(SJ_KEEP_TMUX=sj-no-such-tmux ex bash "$KEEP" -- agent x 2>&1)"
assert_contains "no tmux: says so" "$out" "tmux is not installed"
assert_contains "and runs the command anyway" "$(cat "$SANDBOX/agent.calls")" "args=x"
: > "$SANDBOX/agent.calls"
bash "$KEEP" --as claude -- agent -p hi
assert_contains "off: runs the command directly" "$(cat "$SANDBOX/agent.calls")" "TMUX= pwd"

# tmux is installed but cannot start a session (dead server, unusable socket)
cat > "$SANDBOX/stubbin/brokentmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in has-session) exit 1 ;; new-session) echo "error connecting to socket" >&2; exit 1 ;; esac
EOF
chmod +x "$SANDBOX/stubbin/brokentmux"
: > "$SANDBOX/agent.calls"
out="$(SJ_KEEP_TMUX=brokentmux ex bash "$KEEP" -- agent y 2>&1)"
assert_contains "tmux failing: says so" "$out" "tmux could not start a session"
assert_contains "and runs the command anyway" "$(cat "$SANDBOX/agent.calls")" "args=y"

section "a resume offers the agent still running here"
# here <name>… : these sessions exist, detached, started in this folder
here() { : > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/tmux.paths"; : > "$SANDBOX/tmux.attached"
         for n in "$@"; do printf '%s\n' "$n" >> "$SANDBOX/tmux.sessions"; printf '%s\t%s\n' "$n" "$work" >> "$SANDBOX/tmux.paths"; done; }
here sj-claude-my-project
out="$(dec --as claude -- claude -c)"
assert_contains "claude -c: offers the detached session" "$out" "offer sj-claude-my-project"
assert_contains "and would otherwise start the next one" "$out" "wrap sj-claude-my-project-2"
for a in "claude --continue" "claude -r" "claude --resume" "claude --resume=abc" "opencode -c" "opencode --session x" "codex resume"; do
  read -r h rest <<<"$a"; here "sj-$h-my-project"
  # shellcheck disable=SC2086
  assert_contains "offers on: $a" "$(dec --as "$h" -- $a)" "offer sj-$h-my-project"
done
here sj-claude-my-project
case "$(dec --as claude -- claude)" in *offer*) _no "a plain launch is a second agent, no offer" "offered" ;; *) _ok "a plain launch is a second agent, no offer" ;; esac
echo sj-claude-my-project > "$SANDBOX/tmux.attached"
case "$(dec --as claude -- claude -c)" in *offer*) _no "not when it is attached elsewhere" "offered" ;; *) _ok "not when it is attached elsewhere" ;; esac
here sj-claude-my-project; printf 'sj-claude-my-project\t/elsewhere\n' > "$SANDBOX/tmux.paths"
case "$(dec --as claude -- claude -c)" in *offer*) _no "not when it was started in another folder" "offered" ;; *) _ok "not when it was started in another folder" ;; esac
here sj-opencode-my-project
case "$(dec --as claude -- claude -c)" in *offer*) _no "not another harness's session" "offered" ;; *) _ok "not another harness's session" ;; esac
here sj-claude-my-project-old
case "$(dec --as claude -- claude -c)" in *offer*) _no "not a name that merely starts the same" "offered" ;; *) _ok "not a name that merely starts the same" ;; esac
here sj-claude-my-project sj-claude-my-project-3
assert_contains "the newest of several" "$(dec --as claude -- claude -c)" "offer sj-claude-my-project-3"
here sj-claude-my-project
case "$(dec --as claude --no-offer -- claude -c)" in *offer*) _no "--no-offer: not asked (sj resume looked by id)" "offered" ;; *) _ok "--no-offer: not asked (sj resume looked by id)" ;; esac

here sj-claude-my-project; : > "$SANDBOX/agent.calls"; rm -f "$SANDBOX/tmux.new" "$SANDBOX/tmux.attach"
out="$(echo | ex bash "$KEEP" --as claude -- agent -c 2>&1)"
assert_eq "Enter attaches to it" "=sj-claude-my-project" "$(cat "$SANDBOX/tmux.attach" 2>/dev/null)"
assert_eq "and starts nothing new" "" "$(cat "$SANDBOX/tmux.new" 2>/dev/null)$(cat "$SANDBOX/agent.calls")"
assert_contains "says why it asks" "$out" "still running in this folder, detached"
here sj-claude-my-project; rm -f "$SANDBOX/tmux.new" "$SANDBOX/tmux.attach"
out="$(echo n | ex bash "$KEEP" --as claude -- agent -c 2>&1)"
assert_eq "n starts the new session" "sj-claude-my-project-2" "$(cat "$SANDBOX/tmux.new" 2>/dev/null)"
assert_contains "and says the old one keeps running" "$out" "'sj-claude-my-project' keeps running"
here sj-claude-my-project; rm -f "$SANDBOX/tmux.new" "$SANDBOX/tmux.attach"
ex bash "$KEEP" --as claude -- agent -c </dev/null >/dev/null 2>&1
assert_eq "no answer at all: never blocks, starts the new one" "sj-claude-my-project-2" "$(cat "$SANDBOX/tmux.new" 2>/dev/null)"
assert_eq "without attaching" "" "$(cat "$SANDBOX/tmux.attach" 2>/dev/null)"
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/tmux.paths"; : > "$SANDBOX/tmux.attached"; : > "$SANDBOX/agent.calls"

section "ls"
printf 'sj-claude-a\nother\n' > "$SANDBOX/tmux.sessions"
out="$(bash "$KEEP" ls)"
assert_contains "lists kept sessions" "$out" "sj-claude-a"
case "$out" in *other*) _no "hides sessions it didn't make" "$out" ;; *) _ok "hides sessions it didn't make" ;; esac

section "the shell functions"
for sh in bash zsh; do
  command -v "$sh" >/dev/null 2>&1 || { skip "$sh: opencode/codex pass through without a terminal" "$sh not installed"; continue; }
  : > "$SANDBOX/agent.calls"
  ln -sf "$SANDBOX/stubbin/agent" "$SANDBOX/stubbin/opencode"
  # shellcheck disable=SC2016  # expands in the inner shell
  ( SCRUBJAY_KEEP=always "$sh" -c '. "$0"; opencode serve --port 1' "$APP/bin/sj-shell.sh" </dev/null >/dev/null 2>&1 )
  assert_contains "$sh: opencode passes through without a terminal" "$(cat "$SANDBOX/agent.calls")" "args=serve --port 1"
done
rm -f "$SANDBOX/stubbin/opencode"
# Claude Code's Bash tool replays a snapshot of the user's shell functions and leaves out every name
# starting with "_" (taken for completion helpers): a wrapper calling one is broken there.
helpers="$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)() *{.*/\1/p; s/^function \([A-Za-z_][A-Za-z0-9_]*\).*/\1/p' "$APP/bin/sj-shell.sh" | grep '^_' | tr '\n' ' ')"
assert_eq "no shell function name starts with _" "" "$helpers"

section "--detach: a new session from inside tmux, for the picker's popup"
: > "$SANDBOX/agent.calls"; rm -f "$SANDBOX/tmux.detached"
out="$(cd "$work" && TMUX=/tmp/real,1,0 bash "$KEEP" --detach --as claude -- agent --resume X </dev/null 2>/dev/null)"; rc=$?
assert_eq "exits 0" 0 "$rc"
assert_contains "prints the new session's name" "$out" "sj-claude-my-project"
assert_eq "started detached" 1 "$(grep -c . "$SANDBOX/tmux.detached" 2>/dev/null || echo 0)"
assert_contains "the agent ran, in this folder, with the caller's environment" "$(cat "$SANDBOX/agent.calls")" "args=--resume X FOO="
assert_contains "in the folder it was asked from" "$(cat "$SANDBOX/agent.calls")" "pwd=$work"
out="$(cd "$work" && SCRUBJAY_KEEP=off bash "$KEEP" --detach --as claude -- agent </dev/null 2>/dev/null)"
assert_contains "SCRUBJAY_KEEP is not asked" "$out" "sj-claude-my-project-"
check_fails "no tmux: fails, runs nothing" env SJ_KEEP_TMUX=sj-no-such-tmux bash "$KEEP" --detach -- agent

section "sj-doctor and the install hint"
d() { bash "$APP/bin/sj-doctor.sh" harnesses 2>&1; }
assert_contains "off: suggests it" "$(d)" "set SCRUBJAY_KEEP=ssh"
out="$(SCRUBJAY_KEEP=ssh d)"
assert_contains "on, with tmux: says so" "$out" "keep: SCRUBJAY_KEEP=ssh, agents run inside tmux"
out="$(SCRUBJAY_KEEP=ssh SJ_KEEP_TMUX=sj-no-such-tmux d)"; rc=0
SCRUBJAY_KEEP=ssh SJ_KEEP_TMUX=sj-no-such-tmux bash "$APP/bin/sj-doctor.sh" --quiet harnesses >/dev/null 2>&1 || rc=$?
assert_contains "on, without tmux: a failure" "$out" "but tmux is not installed"
assert_contains "with the command that installs it" "$out" "fix: "
assert_eq "and a non-zero exit" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
assert_contains "a bad value is a failure" "$(SCRUBJAY_KEEP=yes d)" "is not off, ssh or always"
# the hint names whichever package manager is here; with none it still says what to install
section "a kept session is an agent of its own, not the caller's child"
cat > "$SANDBOX/stubbin/envagent" <<'EOF'
#!/usr/bin/env bash
env | cut -d= -f1 | grep -E '^(CLAUDE|ANTHROPIC|KEEPME)' | sort | tr '\n' ' ' > "$SANDBOX/env.seen"
EOF
chmod +x "$SANDBOX/stubbin/envagent"; : > "$SANDBOX/tmux.sessions"
ex CLAUDECODE=1 CLAUDE_PID=42 CLAUDE_EFFORT=high CLAUDE_CODE_SESSION_ID=x CLAUDE_CODE_CHILD_SESSION=1 \
   CLAUDE_CODE_MESSAGING_SOCKET=/s CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_EXECPATH=/c \
   CLAUDE_CONFIG_DIR=/cfg ANTHROPIC_MODEL=m KEEPME=1 bash "$KEEP" -- envagent >/dev/null 2>&1
seen=" $(cat "$SANDBOX/env.seen")"
for v in CLAUDECODE CLAUDE_PID CLAUDE_EFFORT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_EXECPATH; do
  case "$seen" in *" $v "*) _no "dropped: $v" "still set" ;; *) _ok "dropped: $v" ;; esac
done
for v in CLAUDE_CONFIG_DIR ANTHROPIC_MODEL KEEPME; do assert_contains "kept: $v" "$seen" " $v "; done

section "Remote Control for a kept Claude session (SCRUBJAY_CLAUDE_RC=on)"
cat > "$SANDBOX/stubbin/rcagent" <<'EOF'
#!/usr/bin/env bash
{ printf 'args='; printf '[%s]' "$@"; printf ' presence=%s\n' "${CLAUDE_CLIENT_PRESENCE_FILE:-}"; } >> "$SANDBOX/rc.calls"
[ -n "${CLAUDE_CLIENT_PRESENCE_FILE:-}" ] && [ -f "$CLAUDE_CLIENT_PRESENCE_FILE" ] && echo present >> "$SANDBOX/rc.calls"
exit 0
EOF
chmod +x "$SANDBOX/stubbin/rcagent"
PRES="$(bash -c '. "$1/bin/lib.sh"; sj_progress_dir' _ "$APP")/presence"
host="$(bash -c '. "$1/bin/lib.sh"; sj_host' _ "$APP")"
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
mkdir -p "$SANDBOX/rcbin"; ln -sf "$SANDBOX/stubbin/rcagent" "$SANDBOX/rcbin/claude"
ex SCRUBJAY_CLAUDE_RC=on bash "$KEEP" --as claude -- "$SANDBOX/rcbin/claude" --model opus >/dev/null 2>&1
got="$(head -n 1 "$SANDBOX/rc.calls")"
assert_contains "the flag, named after host and session" "$got" "args=[--remote-control][$host · sj-claude-my-project][--model][opus]"
assert_contains "the presence file is set" "$got" "presence=$PRES/sj-claude-my-project"
assert_eq "attached at the start: present" "present" "$(sed -n 2p "$SANDBOX/rc.calls")"
assert_eq "the session over: its files gone" "" "$(ls "$PRES" 2>/dev/null)"
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
ex SCRUBJAY_CLAUDE_RC=on bash "$KEEP" --as claude -- rcagent --rc mine >/dev/null 2>&1
assert_contains "a launch with its own --rc: left as it is" "$(cat "$SANDBOX/rc.calls")" "args=[--rc][mine] presence="
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
ex bash "$KEEP" --as claude -- rcagent >/dev/null 2>&1
assert_contains "off by default" "$(cat "$SANDBOX/rc.calls")" "args=[] presence="
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
ex SCRUBJAY_CLAUDE_RC=on bash "$KEEP" --as opencode -- rcagent >/dev/null 2>&1
assert_contains "not for another harness" "$(cat "$SANDBOX/rc.calls")" "args=[] presence="
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
ex SCRUBJAY_CLAUDE_RC=on bash "$KEEP" --detach --as claude -- rcagent >/dev/null 2>&1
assert_contains "--detach: the flag too" "$(head -n 1 "$SANDBOX/rc.calls")" "[--remote-control]"
assert_eq "--detach: nobody attached, not present" "" "$(sed -n 2p "$SANDBOX/rc.calls")"
cat > "$SANDBOX/stubbin/rcwrap" <<'EOF2'
#!/usr/bin/env bash
shift; exec rcagent "$@"
EOF2
chmod +x "$SANDBOX/stubbin/rcwrap"
: > "$SANDBOX/tmux.sessions"; : > "$SANDBOX/rc.calls"
ex SCRUBJAY_CLAUDE_RC=on bash "$KEEP" --as claude -- bash "$SANDBOX/stubbin/rcwrap" 48a9b66a >/dev/null 2>&1
assert_contains "a wrapper --as claude: the flag last, handed on (not to bash)" "$(head -n 1 "$SANDBOX/rc.calls")" \
  "args=[--remote-control][$host · sj-claude-my-project] presence="
mkdir -p "$PRES"; : > "$PRES/sj-claude-x.rc"; : > "$PRES/sj-claude-x"
bash "$KEEP" presence sj-claude-x
assert_eq "presence: no client, the file goes" "no" "$([ -f "$PRES/sj-claude-x" ] && echo yes || echo no)"
bash "$KEEP" presence sj-claude-y
assert_eq "presence: a session without Remote Control leaves nothing" "no" "$([ -f "$PRES/sj-claude-y" ] && echo yes || echo no)"
bash "$KEEP" presence ../etc
assert_eq "presence: not an sj session, nothing" "sj-claude-x.rc" "$(cd "$PRES" && echo *)"
rm -rf "$PRES"

assert_contains "install hint names the package" "$(bash -c '. "$1/bin/lib.sh"; sj_install_hint tmux' _ "$APP")" "tmux"
assert_eq "no package manager: still useful" "install 'tmux' with this system's package manager" \
  "$(PATH=/nonexistent /bin/bash -c '. "$1/bin/lib.sh"; sj_install_hint tmux' _ "$APP")"

finish
