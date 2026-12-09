#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Keep an agent running when the terminal goes away: run it inside a named tmux session, so closing
# the SSH connection detaches it instead of hanging it up mid-turn.
#
#   usage: sj-keep.sh [--as <harness>] [--force] [--no-offer] [--explain] -- <cmd> [args…]
#          sj-keep.sh --detach [--as <harness>] [--parent <terminal>] -- <cmd> [args…]
#                                          start it in a new detached sj-* session, even from inside
#                                          tmux, and print the session's name (the picker's popup
#                                          then switches to it); SCRUBJAY_KEEP is not asked. With
#                                          --parent (hc keeper), a child of that terminal that
#                                          outlives it: Herdr shows it under the parent's tab
#          sj-keep.sh ls                   the sj-* sessions on this machine, and how to reattach
#
# bin/sj-shell.sh routes the interactive `claude`, `opencode` and `codex` commands through here;
# anything else can be wrapped by hand (`sj-keep.sh -- pi`). With --as, only an interactive TUI
# launch of that harness is wrapped: `claude -p`, `claude --bg`, `opencode serve`, `codex exec`,
# --version, subcommands … run directly. --force wraps regardless of the arguments (a resume).
# --explain prints the decision instead of acting on it.
#
# SCRUBJAY_KEEP (env or ~/.config/scrubjay/config) says when to wrap:
#   off     never (default)
#   ssh     when this shell came in over SSH — the case that loses sessions
#   always  whenever not already inside tmux
#
# It never blocks a launch: already inside tmux, no terminal, or no tmux installed (one line on
# stderr) and the command simply runs as it would have. The session is named sj-<harness>-<folder>,
# -2, -3 … when taken: a second agent in the same folder gets its own session, never the first's.
#
# A RESUME is the exception (claude -c/--continue/-r/--resume, opencode -c/--continue/-s/--session,
# codex resume). When this harness still has a detached session that was started in this folder,
# that is almost always the agent you are coming back to, still running. A fresh resume would load
# the same conversation into a second process: it misses whatever the first one did after you left,
# and both keep writing to one transcript. So it asks first, "attach to it instead? [Y/n]". Enter
# attaches; n (or no answer, e.g. a closed stdin) starts the new session as before. --no-offer skips
# the question: bin/sj.sh passes it, because `sj resume` has already looked for that session by its
# id, which is a better guess than "something detached in this folder".
#
# SCRUBJAY_CLAUDE_RC=on: a kept Claude session also gets Remote Control (`--remote-control "<host> ·
# <session>"`), so the Claude app can open it and answer its prompts, and a phone push links straight
# to it (bin/sj-notify.sh). It also gets CLAUDE_CLIENT_PRESENCE_FILE, a file that exists while a tmux
# client is attached (global tmux hooks in slot 77 call `sj-keep.sh presence <session>`), so Claude's
# own pushes, if turned on, come only when nobody is at the terminal — the rule the ntfy push follows.
# The flag goes after `claude` itself; a wrapper launched `--as claude` (`bash sj-claude-resume.sh`,
# `bash sj.sh resume`) gets it last, which the wrapper hands on to claude.
set -uo pipefail

SELF="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# ── inside the tmux session: become the caller's environment, then run ─────────────────────────────
# Top level on purpose: sourcing `declare -x` lines inside a function would make them local.
# `--inner <envfile|-> [--as <harness>] -- <cmd…>`; "-" when there is no caller to take it from (hc
# running a resume command after the core was lost).
if [ "${1:-}" = --inner ]; then
  envf="${2:-}"; shift 2; inner_as=""
  [ "${1:-}" = --as ] && { inner_as="${2:-}"; shift 2; }
  [ "${1:-}" = -- ] && shift
  if [ -f "$envf" ]; then
    # A keeper that is already running (a tmux server, the hc core) hands a new session ITS
    # environment, which may be days old (another SSH_AUTH_SOCK, PATH, CLAUDE_CONFIG_DIR …). Replace
    # it with the caller's, keeping only what the keeper itself set for this place.
    _t="${TMUX:-}" _tp="${TMUX_PANE:-}" _ht="${HC_TERMINAL_ID:-}" _hs="${HC_TERMINAL_SOCKET:-}" _ho="${OSC7577_TOKEN:-}"
    for _v in $(compgen -e); do unset "$_v" 2>/dev/null; done
    # shellcheck disable=SC1090  # written by `export -p` below, moments ago
    . "$envf" 2>/dev/null
    rm -f "$envf"
    export TMUX="$_t" TMUX_PANE="$_tp"
    [ -n "$_ht" ] && export HC_TERMINAL_ID="$_ht" HC_TERMINAL_SOCKET="$_hs" OSC7577_TOKEN="$_ho"
    unset _t _tp _ht _hs _ho _v
  fi
  # Launched from inside an agent (the sj picker, an agent running `sj resume`), the caller's
  # environment carries that agent's own session: its id, pid, messaging socket. Claude then starts
  # as its child and never enters the live-session registry — no sj ls, no reaping, no Remote
  # Control link. A kept session is a new agent of its own. The same holds for a keeper started from
  # an agent, whose environment every session it runs inherits.
  # shellcheck source=bin/lib.sh  # functions only: nothing of it reaches the agent's environment
  . "$(dirname "$SELF")/lib.sh"
  for _v in $(sj_agent_vars); do unset "$_v"; done; unset _v
  # This session's own presence file comes from launch_cmd, never from the caller: an agent's
  # inherited one would be deleted by the trap below when this session ends.
  if [ -n "${SJ_KEEP_PRESENCE_FILE:-}" ]; then export CLAUDE_CLIENT_PRESENCE_FILE="$SJ_KEEP_PRESENCE_FILE"; fi
  unset SJ_KEEP_PRESENCE_FILE
  # In an hc terminal: the announcer tells hc how to bring this conversation back if the core is
  # lost (OSC 7577). It holds the token; the agent and everything it runs never see it.
  announcer=""
  if [ -n "${HC_TERMINAL_ID:-}" ] && [ -n "${OSC7577_TOKEN:-}" ]; then
    _tok="$OSC7577_TOKEN"; unset OSC7577_TOKEN
    OSC7577_TOKEN="$_tok" bash "$SELF" announce "$$" "${inner_as:-$(basename "$1")}" </dev/null 2>/dev/null &
    announcer=$!; unset _tok
  fi
  # The presence files go with the session, also when tmux kills it (kill-session: SIGHUP).
  if [ -n "${CLAUDE_CLIENT_PRESENCE_FILE:-}" ]; then
    trap 'rm -f "$CLAUDE_CLIENT_PRESENCE_FILE" "$CLAUDE_CLIENT_PRESENCE_FILE.rc"' EXIT
    trap 'exit 129' HUP; trap 'exit 143' TERM
  fi
  "$@"; rc=$?
  [ -n "$announcer" ] && kill "$announcer" 2>/dev/null
  # An agent that fails at startup would otherwise take its error message with the closing session.
  # hc keeps a finished terminal's screen, and `sj attach` reports how it ended.
  if [ "$rc" -ne 0 ] && [ -z "${HC_TERMINAL_ID:-}" ]; then
    printf '\n[scrubjay] %s exited with status %d. Press Enter to close this session.\n' "$1" "$rc"
    read -r _ || true
  fi
  exit "$rc"
fi

APP="$(cd -P "$(dirname "$SELF")/.." && pwd)"
. "$APP/bin/lib.sh"
TMUX_BIN="${SJ_KEEP_TMUX:-tmux}"   # tests point this at a stub (presence: tmux's own hooks)

# ── sj-keep.sh announce <inner pid> <harness> — in an hc terminal, beside the agent ─────────────────
# hc brings a kept terminal back after its core is lost by running what a process in it last
# announced (OSC 7577), as long as that process is gone and was not the terminal's root. The agent
# cannot announce itself, so this does it for the agent: once the session id is known (sj-live.sh
# mark writes <run>/keep/<terminal>: sid, pid), and again whenever it changes (/clear, /resume, a
# new process after a resume), it announces `sj-keep.sh --inner - -- <the harness's resume command>`
# owned by the agent's pid. An agent that ends normally takes the record with it. Ends with --inner.
if [ "${1:-}" = announce ]; then
  inner="${2:-}" h="${3:-claude}" tok="${OSC7577_TOKEN:-}"; unset OSC7577_TOKEN
  [ -n "$tok" ] && [ -n "${HC_TERMINAL_ID:-}" ] && [ "${inner:-0}" -gt 1 ] 2>/dev/null || exit 0
  case "$HC_TERMINAL_ID" in *[!A-Za-z0-9_-]*) exit 0 ;; esac
  sj_load_config
  f="$(sj_progress_dir)/keep/$HC_TERMINAL_ID"
  b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
  sha256() {
    if sj_has sha256sum; then sha256sum | cut -d' ' -f1
    elif sj_has shasum; then shasum -a 256 | cut -d' ' -f1
    else openssl dgst -sha256 -r | cut -d' ' -f1; fi
  }
  last=""
  while kill -0 "$inner" 2>/dev/null; do
    sid="" pid=""
    [ -f "$f" ] && IFS=$'\t' read -r sid pid < "$f"
    if [ -n "$sid" ] && [ "$sid	$pid" != "$last" ] && kill -0 "$pid" 2>/dev/null; then
      resume="$(sj_adapter_call "$h" sjh_resume_cmd "$sid" 2>/dev/null)"
      if [ -n "$resume" ]; then
        read -r -a words <<<"$resume"
        argv=""
        for w in bash "$SELF" --inner - --as "$h" -- "${words[@]}"; do argv="$argv${argv:+,}$(b64 "$w")"; done
        body="pid=$pid:time=$(date +%s):argv=$argv:cwd=$(b64 "$PWD")"
        printf '\033]7577;%s:mac=%s\033\\' "$body" "$(printf '%s' "$body:$tok" | sha256)"
        last="$sid	$pid"
      fi
    fi
    sleep "${SJ_ANNOUNCE_EVERY:-2}"
  done
  exit 0
fi

sj_load_config
sj_load_keeper

# ── sj-keep.sh presence <session> — the tmux hooks: the file exists while a client is attached ──────
# Only for a session started with Remote Control (its .rc marker), so other sessions leave nothing.
if [ "${1:-}" = presence ]; then
  n="${2:-}"; d="$(sj_progress_dir)/presence"
  case "$n" in sj-*) ;; *) exit 0 ;; esac
  case "$n" in */*|*..*) exit 0 ;; esac
  [ -f "$d/$n.rc" ] || exit 0
  if [ "$("$TMUX_BIN" display-message -p -t "=$n" '#{session_attached}' 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null
  then touch "$d/$n"; else rm -f "$d/$n"; fi
  exit 0
fi

# ── sj-keep.sh ls ─────────────────────────────────────────────────────────────────────────────────
if [ "${1:-}" = ls ]; then
  sjk_available || { echo "sj-keep: $(sj_keeper) is not installed"; exit 0; }
  rows="$(sjk_groups)"
  [ -n "$rows" ] || { echo "no kept sessions on $(sj_host)"; exit 0; }
  printf '%s\n' "$rows" | while IFS=$'\t' read -r _ n a p; do
    printf '%-32s %-9s %s\n' "$n" "$([ "$a" = 1 ] && echo attached || echo detached)" "$p"; done
  echo "reattach: $(sjk_attach_hint '<name>')   (detach again: $(sjk_detach_keys))"
  exit 0
fi

as="" force=0 explain=0 offer=1 detach=0 SJK_PARENT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --as)      as="${2:-}"; shift 2 ;;
    --force)   force=1; shift ;;
    --no-offer) offer=0; shift ;;
    --explain) explain=1; shift ;;
    --detach)  detach=1; shift ;;
    --parent)  # read by the sourced keeper's sjk_start; deliberately not exported
               # shellcheck disable=SC2034
               SJK_PARENT="${2:-}"; shift 2 ;;
    --)        shift; break ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$SELF"; exit 0 ;;
    *)         echo "sj-keep: unknown flag '$1' (the command goes after --)" >&2; exit 2 ;;
  esac
done
[ $# -gt 0 ] || { echo "usage: sj-keep.sh [--as <harness>] [--force] [--no-offer] [--explain] -- <cmd> [args…]" >&2; exit 2; }

# interactive <harness> <args…> — 0 when this is a launch of the harness's TUI, the thing worth keeping
interactive() {
  local h="$1" a; shift
  for a in "$@"; do
    case "$a" in -h|--help|-v|-V|--version) return 1 ;; esac
  done
  case "$h" in
    claude)
      for a in "$@"; do case "$a" in -p|--print|--bg|--background) return 1 ;; esac; done
      case "${1:-}" in
        agents|attach|auth|auto-mode|config|daemon|doctor|gateway|import|install|logs|mcp|\
        migrate-installer|plugin|plugins|purge|respawn|rm|setup-token|stop|kill|ultrareview|update|upgrade)
          return 1 ;;
      esac
      return 0 ;;
    opencode)
      # The TUI is `opencode [project] [flags]`; every other first word is a subcommand (and
      # `attach` is a client of a server that already outlives it).
      [ $# -eq 0 ] && return 0
      case "$1" in -*) return 0 ;; esac
      [ -d "$1" ] && return 0
      return 1 ;;
    codex)
      [ $# -eq 0 ] && return 0
      case "$1" in -*|resume|fork) return 0 ;; esac
      case "$1" in *" "*) return 0 ;; esac          # a prompt, not a subcommand
      return 1 ;;
    *) return 0 ;;
  esac
}

decide() {  # prints "wrap" or "direct: <why>"
  local mode="${SCRUBJAY_KEEP:-off}"
  case "$mode" in
    off|'') echo "direct: SCRUBJAY_KEEP is off"; return ;;
    ssh)    [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ] || { echo "direct: not an SSH session"; return; } ;;
    always) ;;
    *)      echo "direct: SCRUBJAY_KEEP='$mode' is not off|ssh|always"; return ;;
  esac
  sjk_inside && { echo "direct: already inside $(sj_keeper)"; return; }
  [ "$on_tty" = 1 ] || { echo "direct: not a terminal"; return; }
  if [ "$force" = 0 ] && [ -n "$as" ] && ! interactive "$as" "${@:2}"; then  # args, not the command
    echo "direct: not an interactive $as session"; return
  fi
  sjk_available || { echo "direct: $(sj_keeper) is not installed"; return; }
  echo wrap
}

session_base() {  # sj-<harness>-<folder>, before any -2, -3 …
  local h="${as:-$(basename "$1")}" d
  d="$(basename "$PWD")"; [ "$PWD" = / ] && d=root
  # tmux reserves . and : in target names
  sjk_group_name "sj-$h-$d"
}

session_name() {  # sj-<harness>-<folder>, unique among this server's sessions
  local base n i=2
  base="$(session_base "$@")"
  n="$base"
  while sjk_has "$n"; do n="$base-$i"; i=$((i + 1)); done
  printf '%s' "$n"
}

# resume_launch <cmd> <args…> — 0 when the launch continues an earlier conversation
resume_launch() {
  local h="${as:-$(basename "$1")}" a; shift
  case "$h" in
    claude)
      for a in "$@"; do case "$a" in -c|--continue|-r|--resume|--resume=*) return 0 ;; esac; done ;;
    opencode)
      for a in "$@"; do case "$a" in -c|--continue|-s|--session|--session=*) return 0 ;; esac; done ;;
    codex)
      [ "${1:-}" = resume ] && return 0 ;;
  esac
  return 1
}

# resume_sid <cmd> <args…> — the session id a claude launch resumes, when it names one
resume_sid() {
  local a prev=""
  [ "${as:-$(basename "$1")}" = claude ] || return 0
  for a in "${@:2}"; do
    case "$prev" in -r|--resume) printf '%s' "$a"; return ;; esac
    case "$a" in --resume=*) printf '%s' "${a#--resume=}"; return ;; esac
    prev="$a"
  done
}

# detached_here <base> — this harness's detached sessions started in this folder, newest first
detached_here() {
  sjk_groups |
    awk -F '\t' -v b="$1" -v d="$PWD" '
      $3 == 0 && $4 == d {
        n = $2
        if (n == b || (index(n, b "-") == 1 && substr(n, length(b) + 2) ~ /^[0-9]+$/)) print
      }' |
    sort -t "$(printf '\t')" -k1,1nr | cut -f2
}

# claude_rc <cmd> <args…> — 0 when this kept launch gets Remote Control (see the header)
claude_rc() {
  local a
  [ "${SCRUBJAY_CLAUDE_RC:-off}" = on ] || return 1
  [ "$(sj_keeper)" = tmux ] || return 1          # its presence files follow tmux's attach hooks
  [ "${as:-$(basename "$1")}" = claude ] || return 1
  interactive claude "${@:2}" || return 1
  for a in "${@:2}"; do case "$a" in --remote-control|--remote-control=*|--rc|--rc=*) return 1 ;; esac; done
  return 0
}

# launch_cmd <session> <cmd> <args…> — sets CMD: the command as it runs in the session; with Remote
# Control, writes the presence export into $envf and points the tmux hooks at `presence`.
launch_cmd() {
  local n="$1" d; shift
  CMD=("$@")
  claude_rc "$@" || return 0
  if [ "$(basename "$1")" = claude ]; then
    CMD=("$1" --remote-control "$(sj_host) · $n" "${@:2}")
  else
    CMD=("$@" --remote-control "$(sj_host) · $n")
  fi
  d="$(sj_progress_dir)/presence"; mkdir -p "$d" 2>/dev/null || return 0
  : > "$d/$n.rc"
  printf 'export SJ_KEEP_PRESENCE_FILE=%q\n' "$d/$n" >> "$envf"
  "$TMUX_BIN" set-hook -g 'client-attached[77]' "run-shell -b \"bash '$SELF' presence '#{session_name}'\"" 2>/dev/null
  "$TMUX_BIN" set-hook -g 'client-detached[77]' "run-shell -b \"bash '$SELF' presence '#{session_name}'\"" 2>/dev/null
  return 0
}

harness() { printf '%s' "${as:-$(basename "$1")}"; }
inner_as() { [ -n "$as" ] && printf '%s\n' --as "$as"; }

if [ "$detach" = 1 ]; then
  sjk_available || { echo "sj-keep: $(sj_keeper) is not installed" >&2; exit 1; }
  name="$(session_name "$@")"
  envf="$( (umask 077; mktemp "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/sj-keep.XXXXXX") )" || exit 1
  export -p > "$envf"
  launch_cmd "$name" "$@"
  mapfile -t ia < <(inner_as)
  if ! sjk_start "$name" 0 "$(harness "$@")" -- "$SELF" --inner "$envf" "${ia[@]+"${ia[@]}"}" -- "${CMD[@]}"; then
    rm -f "$envf"; echo "sj-keep: $(sj_keeper) could not start a session" >&2; exit 1
  fi
  printf '%s\n' "$name"
  exit 0
fi

# Asked out here: inside $(decide) stdout is a pipe, never the terminal.
on_tty=0
if [ "${SJ_KEEP_ASSUME_TTY:-0}" = 1 ] || { [ -t 0 ] && [ -t 1 ]; }; then on_tty=1; fi
verdict="$(decide "$@")"
# A resume with the agent still running here, detached: offer that session (see the header).
# By id when the launch names one (that conversation, attached elsewhere or not), else by folder.
left="" exact=""
if [ "$offer" = 1 ] && [ "$verdict" = wrap ] && resume_launch "$@"; then
  rs="$(resume_sid "$@")"
  [ -n "$rs" ] && left="$(bash "$APP/bin/sj.sh" where "$rs" 2>/dev/null | head -n 1)" && [ -n "$left" ] && exact="$rs"
  [ -n "$left" ] || left="$(detached_here "$(session_base "$@")")"
fi
if [ "$explain" = 1 ]; then
  [ -n "$left" ] && echo "offer $(printf '%s\n' "$left" | head -n 1)"
  if [ "$verdict" = wrap ]; then echo "wrap $(session_name "$@")"; else echo "$verdict"; fi
  exit 0
fi
if [ -n "$left" ]; then
  first="$(printf '%s\n' "$left" | head -n 1)"
  others="$(printf '%s\n' "$left" | sed 1d | tr '\n' ' ')"
  if [ -n "$exact" ]; then echo "scrubjay: '$first' is running ${exact:0:8} right now: a second copy would diverge from it." >&2
  else echo "scrubjay: '$first' is still running in this folder, detached: most likely the agent you are resuming." >&2; fi
  [ -n "$others" ] && echo "scrubjay: also detached here: $others" >&2
  printf 'scrubjay: attach to it instead of starting a second copy? [Y/n] ' >&2
  ans=n; read -r ans || ans=n
  case "$ans" in
    ''|y|Y|yes|Yes) sjk_attach "$first" ;;
  esac
  echo "scrubjay: starting a new session; '$first' keeps running (sj-keep.sh ls)" >&2
fi

if [ "$verdict" != wrap ]; then
  [ "$verdict" = "direct: $(sj_keeper) is not installed" ] &&
    echo "scrubjay: SCRUBJAY_KEEP is on but $(sj_keeper) is not installed, so this session ends with the terminal ($(sj_install_hint "$(sj_keeper)"))" >&2
  exec "$@"
fi

name="$(session_name "$@")"
# The caller's environment, for --inner. A file, not `tmux new -e`: argv is world-readable in /proc,
# and the environment carries tokens. 0600 in the runtime dir; --inner deletes it on read.
envf="$(umask 077; mktemp "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/sj-keep.XXXXXX")" || exec "$@"
export -p > "$envf"
launch_cmd "$name" "$@"
# Attaching now: present from the start (client-attached does not fire for a new session).
[ -f "$(sj_progress_dir)/presence/$name.rc" ] && touch "$(sj_progress_dir)/presence/$name"
mapfile -t ia < <(inner_as)
sjk_start "$name" 1 "$(harness "$@")" -- "$SELF" --inner "$envf" "${ia[@]+"${ia[@]}"}" -- "${CMD[@]}"
# --inner deletes the file the moment it starts, so a file still here means the agent never ran:
# the keeper itself failed (a dead server, an unusable socket). Never block a launch: run it here.
if [ -f "$envf" ]; then
  rm -f "$envf"
  echo "scrubjay: $(sj_keeper) could not start a session, so this one ends with the terminal" >&2
  exec "$@"
fi
if sjk_has "$name"; then
  echo "scrubjay: still running in $(sj_keeper) session '$name'. Reattach with: $(sjk_attach_hint "$name")" >&2
fi
exit 0
