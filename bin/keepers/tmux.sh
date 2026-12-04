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

# sjk_places — TSV <root pid> <place> <group> <attached clients>: every place an agent could run in.
# For tmux, a place is a pane (%id) and its group the session holding it.
sjk_places() {
  sjk_available || return 0
  "$(sjk_bin)" list-panes -a -F "#{pane_pid}$(printf '\t')#{pane_id}$(printf '\t')#{session_name}$(printf '\t')#{session_attached}" 2>/dev/null
}

sjk_has() {  # sjk_has <group> — 0 when the group exists here
  sjk_available && "$(sjk_bin)" has-session -t "=$1" 2>/dev/null
}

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

sjk_remote_attach() {  # sjk_remote_attach <group> — the words that attach on another host (over ssh -t)
  printf 'tmux attach-session -t =%s' "$1"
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
  local now="$1" tab ppid pane session att start act kids line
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
