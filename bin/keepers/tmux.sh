#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
#
# The tmux keeper: agents kept alive in tmux sessions named sj-<harness>-<folder>[-N], one pane each.
# Starting one is bin/sj-keep.sh; this file is everything else sj does with a kept agent. Contract:
# bin/keepers/README.md. Sourced through sj_load_keeper (bin/lib.sh); defines functions only.
# SJ_KEEP_TMUX names the tmux binary, which tests point at a stub.

sjk_bin() { printf '%s' "${SJ_KEEP_TMUX:-tmux}"; }

sjk_available() { sj_has "$(sjk_bin)"; }

sjk_inside() { [ -n "${TMUX:-}" ]; }   # this terminal is already in tmux

# sjk_places — TSV <root pid> <place> <group> <attached clients>: every place an agent could run in.
# For tmux, a place is a pane (%id) and its group the session holding it.
sjk_places() {
  sjk_available || return 0
  "$(sjk_bin)" list-panes -a -F "#{pane_pid}$(printf '\t')#{pane_id}$(printf '\t')#{session_name}$(printf '\t')#{session_attached}" 2>/dev/null
}

sjk_has() {  # sjk_has <group> — 0 when the group exists here
  sjk_available && "$(sjk_bin)" has-session -t "=$1" 2>/dev/null
}

# sjk_viewer <place> — nothing: a tmux pane holds its agent, so the agent's own ancestors find it
sjk_viewer() { return 1; }

sjk_attached() {  # sjk_attached <place> — how many clients look at it (0 when it is gone)
  "$(sjk_bin)" display-message -p -t "$1" '#{session_attached}' 2>/dev/null || echo 0
}

sjk_attach() {  # sjk_attach <group> — put this terminal on it. Never returns.
  if [ -n "${TMUX:-}" ]; then exec "$(sjk_bin)" switch-client -t "=$1"; fi
  exec "$(sjk_bin)" attach-session -t "=$1"
}

sjk_attach_hint() {  # sjk_attach_hint <group> — the command a person types to get there
  printf 'tmux attach -t %s' "$1"
}

sjk_capture() {  # sjk_capture <place> [all] — its screen; with "all", the scrollback too, lines joined
  if [ "${2:-}" = all ]; then "$(sjk_bin)" capture-pane -p -J -S -10000 -t "$1" 2>/dev/null
  else "$(sjk_bin)" capture-pane -p -t "$1" 2>/dev/null; fi
}

sjk_close() {  # sjk_close <place> — close it, whatever still runs there
  "$(sjk_bin)" kill-pane -t "$1" 2>/dev/null
}

# sjk_strays <now> — TSV <place> <group> <idle seconds> <exit line>: detached sj-* panes where sj-keep
# outlived its agent (the pane's process has no children left), oldest first.
sjk_strays() {
  sjk_available || return 0
  local now="${1:-$(date +%s)}" tab ppid pane session att start act kids line
  tab="$(printf '\t')"
  "$(sjk_bin)" list-panes -a -F "#{pane_pid}${tab}#{pane_id}${tab}#{session_name}${tab}#{session_attached}${tab}#{window_activity}${tab}#{pane_start_command}" 2>/dev/null |
    while IFS="$tab" read -r ppid pane session att act start; do
      case "$session" in sj-*) ;; *) continue ;; esac
      case "$start" in *sj-keep.sh*--inner*) ;; *) continue ;; esac
      [ "${att:-0}" = 0 ] || continue
      kids="$(ps -eo ppid= 2>/dev/null | awk -v p="$ppid" '$1 == p' | wc -l | tr -d ' ')"
      [ "$kids" = 0 ] || continue
      line="$(sjk_capture "$pane" | grep -F '[scrubjay]' | tail -n 1)"
      [ -n "$line" ] || continue        # still starting, or not sj-keep's own wait
      line="${line%% Press Enter*}"
      printf '%s\t%s\t%s\t%s\n' "$pane" "$session" "$((now - ${act:-now}))" "$line"
    done | sort -t "$tab" -k3,3nr
}

# sjk_groups — TSV <created epoch> <group> <attached 0|1> <cwd>: this keeper's live sj-* groups
sjk_groups() {
  sjk_available || return 0
  "$(sjk_bin)" list-sessions -F '#{session_created}	#{session_name}	#{?session_attached,1,0}	#{session_path}' 2>/dev/null |
    awk -F '\t' '$2 ~ /^sj-/'
}

# sjk_group_name <name> — a group name tmux accepts (it reserves . and : in targets)
sjk_group_name() { printf '%s' "$1" | tr -c 'A-Za-z0-9_-' '-' | cut -c1-48; }

# sjk_start <group> <attach 0|1> <harness> -- <argv…> — run argv in a new session of that name, in
# this folder; with attach 1, on this terminal until the person detaches.
sjk_start() {
  local g="$1" attach="$2"; shift 3; [ "${1:-}" = -- ] && shift
  if [ "$attach" = 1 ]; then "$(sjk_bin)" new-session -s "$g" -c "$PWD" "$@"
  else "$(sjk_bin)" new-session -d -s "$g" -c "$PWD" "$@"; fi
}

sjk_detach_keys() { printf 'Ctrl-b d'; }

# Steering (bin/sj.sh ctl): not with tmux. send-keys types whatever is on screen, a permission prompt
# included, and tmux cannot tell; hc can. Reading works (sjk_capture).
sjk_send() { echo "scrubjay: sending into an agent needs SCRUBJAY_KEEPER=hc: tmux cannot tell an idle prompt from a permission dialog" >&2; return 3; }
sjk_wait() { return 3; }        # sj ctl wait polls the session's state instead
sjk_interrupt() { echo "scrubjay: interrupting an agent needs SCRUBJAY_KEEPER=hc" >&2; return 3; }
