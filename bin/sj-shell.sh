# shellcheck shell=bash  # sourced by bash AND zsh; written to the subset both share
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Shell integration — SOURCE this from ~/.bashrc / ~/.zshrc; do not execute it. bash and zsh.
# bin/sj-shell-install.sh writes the one line that does so, pointing through ~/.claude/hooks (the
# symlink claude-sync.sh keeps aimed at this app), so an app update reaches every machine with no
# rc edit.
#
# It defines a `claude` function that adds ONE thing to the real binary:
#
#     claude resume <sid>        claude --resume <sid>        claude -r <sid>
#
# resume a session even when it was recorded on ANOTHER machine — bin/sj-claude-resume.sh fetches it
# from the scrubjay archive into this machine's ~/.claude/projects/ (the /sjresume hand-off) and then
# runs the real `claude --resume <full-sid>`. <sid> may be the 8-hex handle or a full id.
#
# Every other invocation goes straight to the binary: the only work done first is one pattern match
# on the argument string, so there is no startup cost to speak of. Only an argument that LOOKS like
# a session id (8–36 hex digits and dashes) is intercepted — `claude --resume` with no value (the
# picker), `--resume <search words>` and `--resume <session name>` are all passed through untouched.
# `resume` is only special as the first word: `claude "resume the build"` is still a prompt.
#
# It also keeps interactive agents alive past the terminal: with SCRUBJAY_KEEP=ssh (or always) in
# ~/.config/scrubjay/config, an interactive `claude`, `opencode` or `codex` launched outside tmux
# runs inside a named tmux session (bin/sj-keep.sh), so closing the SSH connection detaches it
# instead of killing it mid-turn (SCRUBJAY_KEEPER=hc: an hc terminal, also from inside tmux). Inside
# the keeper already, or with no terminal, nothing extra runs at all.

# And `sj`, the front door to every session on every machine: `sj ls`, `sj attach <name|sid8>`, `sj
# resume <sid8>` (bin/sj.sh). Only when nothing else answers to `sj` already: a command, alias or
# function of yours of that name wins, and bin/sj.sh is still there to run by path.

# No helper name starts with "_": Claude Code's shell snapshot drops those, which breaks `claude` in
# its Bash tool. tests/test_keep.sh checks.
sjsh_is_sid() {  # sjsh_is_sid <arg> — 0 when it looks like a session id or an 8+ hex prefix of one
  case "$1" in *[!0-9a-fA-F-]*|'') return 1 ;; esac
  [ "${#1}" -ge 8 ] && [ "${#1}" -le 36 ]
}

# Which keeper holds kept agents, read once when this file is sourced: with hc, tmux is only where the
# person looks, so a launch inside tmux still goes to hc. One grep, no sourcing of the config here.
SJSH_KEEPER="$(sed -n 's/.*SCRUBJAY_KEEPER:*=\([a-z]*\).*/\1/p' "$HOME/.config/scrubjay/config" 2>/dev/null | tail -n 1)"

# sjsh_keep [sj-keep flags] -- <cmd> [args…] — run it, through bin/sj-keep.sh when that could matter
sjsh_keep() {
  if [ -z "${HC_TERMINAL_ID:-}" ] && { [ -z "${TMUX:-}" ] || [ "${SCRUBJAY_KEEPER:-$SJSH_KEEPER}" = hc ]; } &&
     [ -t 0 ] && [ -t 1 ]; then
    bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj-keep.sh" "$@"; return
  fi
  while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
  shift
  command "$@"
}

function opencode { sjsh_keep --as opencode -- opencode "$@"; }
function codex    { sjsh_keep --as codex -- codex "$@"; }

function claude {
  # fast path: nothing that could be a resume — hand over before doing anything else
  case " $* " in
    *" resume "*|*" -r "*|*" --resume "*|*" --resume="*) ;;
    *) sjsh_keep --as claude -- claude "$@"; return ;;
  esac

  local sid="" flag="" a
  local -a rest
  rest=()
  if [ "$1" = resume ]; then
    if [ $# -ge 2 ] && sjsh_is_sid "$2"; then sid="$2"; shift 2; rest=("$@"); fi
  else
    for a in "$@"; do
      if [ -n "$flag" ]; then                       # the value after -r / --resume
        if [ -z "$sid" ] && sjsh_is_sid "$a"; then sid="$a"; flag=""; continue; fi
        rest+=("$flag"); flag=""
      fi
      case "$a" in
        -r|--resume) [ -z "$sid" ] && { flag="$a"; continue; } ;;
        --resume=*)  if [ -z "$sid" ] && sjsh_is_sid "${a#--resume=}"; then sid="${a#--resume=}"; continue; fi ;;
      esac
      rest+=("$a")
    done
    [ -n "$flag" ] && rest+=("$flag")
  fi

  if [ -z "$sid" ]; then sjsh_keep --as claude -- claude "$@"; return; fi
  sjsh_keep --as claude --force -- bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj-claude-resume.sh" "$sid" "${rest[@]}"
}

# `command -v` says "sj" for any function, ours (this file sourced twice) or yours; the body tells.
case "$(command -v sj 2>/dev/null)" in
  '') sjsh_own_sj=1 ;;
  sj) case "$(typeset -f sj 2>/dev/null)" in *bin/sj.sh*) sjsh_own_sj=1 ;; *) sjsh_own_sj=0 ;; esac ;;
  *)  sjsh_own_sj=0 ;;
esac
if [ "$sjsh_own_sj" = 1 ]; then
  function sj { bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj.sh" "$@"; }
fi
unset sjsh_own_sj

# The login question (`sj offer`): once per interactive SSH login, outside tmux and outside an agent,
# when a phone push went out in the last hour (a cheap look first; sj.sh applies the real window).
if [ -z "${SJSH_OFFERED:-}" ] && [ -z "${TMUX:-}" ] && [ -z "${CLAUDECODE:-}" ] &&
   [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ]; then
  case $- in
    *i*)
      export SJSH_OFFERED=1
      _sj_offer() {
        if [ -n "$(find "${SCRUBJAY_RUN_DIR:-$HOME/.scrubjay/run}/notify" -name '*.push' -mmin -60 2>/dev/null | head -n 1)" ]; then
          bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj.sh" offer
        fi
      }
      if [ -n "${ZSH_VERSION:-}" ]; then
        # zsh asks at the first prompt, not while the rc runs, and talks to the terminal itself: an instant
        # prompt (Powerlevel10k) takes stdin and stdout away from startup code, so a question
        # asked there is never seen.
        _sj_offer_once() {
          add-zsh-hook -d precmd _sj_offer_once
          # $TTY, the terminal's real name: tmux won't attach a client on /dev/tty.
          # shellcheck disable=SC2094  # one terminal, read and written on purpose
          if [ -n "${TTY:-}" ] && [ -r "$TTY" ] && [ -w "$TTY" ]; then _sj_offer <"$TTY" >"$TTY" 2>&1; fi
          unfunction _sj_offer _sj_offer_once
        }
        autoload -Uz add-zsh-hook && add-zsh-hook precmd _sj_offer_once
      else
        _sj_offer; unset -f _sj_offer
      fi ;;
  esac
fi
