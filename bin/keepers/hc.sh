#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
#
# The hc keeper: agents kept alive in herdr-core terminals (`hc`), one per agent, named
# sj-<harness>-<folder>[-N]. A place is the terminal's address (t7), its group the name. Contract:
# bin/keepers/README.md. Sourced through sj_load_keeper (bin/lib.sh); defines functions only.
# SJ_HC_BIN names the hc binary, which tests point at a stub. Every call goes through sj_hc (bin/lib.sh),
# without the calling agent's variables.
#
# Only hc's documented JSON is read (`ls`, `get`). hc does not say whether anyone is attached, so
# `sj attach` sets the label sj.viewer while it is attached: an `hc attach` by hand is not seen.
# Started terminals carry --keep: when the hc core is lost, hc runs again what the terminal last
# announced over OSC 7577, which sj-keep.sh's announcer keeps at the harness's resume command.

sjk_bin() { printf '%s' "${SJ_HC_BIN:-hc}"; }

# The hc release scrubjay was last tested with (sj-doctor notes another). hc is 0.1.x and its Linux
# builds are unsigned: update on purpose, not on every release.
sjk_hc_tested() { printf '0.1.23'; }

sjk_available() { sj_has "$(sjk_bin)"; }

sjk_inside() { [ -n "${HC_TERMINAL_ID:-}" ]; }   # this terminal is already one of hc's

# sjk_hc_get <t> — one terminal's JSON, or nothing
sjk_hc_get() { sj_hc get "$1" --json 2>/dev/null | jq -ce 'select(type == "object" and .address)' 2>/dev/null; }

# sjk_hc_each [--all] — the JSON of every live terminal (with --all, finished ones too), one per line.
# `ls` leaves out pid, labels and times, so each is read with `get`.
sjk_hc_each() {
  sjk_available || return 0
  local t
  for t in $(sj_hc ls "$@" --json 2>/dev/null | jq -r '.terminals[]?.address // empty' 2>/dev/null); do
    sjk_hc_get "$t"
  done
}

# sjk_places — TSV <root pid> <place> <group> <attached clients>
sjk_places() {
  sjk_hc_each | jq -r '[(.pid // 0 | tostring), .address, (.name // .address),
    (if (.labels["sj.viewer"] // "") == "" then "0" else "1" end)] | @tsv' 2>/dev/null
}

sjk_has() {  # sjk_has <group> — 0 when a live terminal has that name
  sjk_available || return 1
  [ "$(sjk_hc_get "$1" | jq -r '.state' 2>/dev/null)" = live ]
}

sjk_attached() {  # sjk_attached <place> — 1 while `sj attach` looks at it, else 0
  sjk_hc_get "$1" | jq -r 'if (.labels["sj.viewer"] // "") == "" then "0" else "1" end' 2>/dev/null | grep . || echo 0
}

# sjk_viewer <t> — the pid of the `sj attach` on this host that looks at it (its sj.viewer label is
# <host>.<pid>), so a tmux status bar can tell which of its panes shows the terminal
sjk_viewer() {
  local v; v="$(sjk_hc_get "$1" | jq -r '.labels["sj.viewer"] // ""' 2>/dev/null)"
  [ "${v%.*}" = "$(sj_host)" ] || return 1
  case "${v##*.}" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "${v##*.}"
}

# sjk_view <t> — put this terminal on it until the person detaches or it ends, marked as attached
# meanwhile. A finished one is reported instead: hc would show an empty screen.
sjk_view() {
  local j state viewer rc
  j="$(sjk_hc_get "$1")" || { echo "scrubjay: no hc terminal '$1'" >&2; return 1; }
  state="$(jq -r '.state' <<<"$j")"
  if [ "$state" != live ]; then
    echo "scrubjay: '$1' has finished ($(jq -r '[.reason // "ended", (if .exit_code == null then empty else "status \(.exit_code)" end)] | join(", ")' <<<"$j")). Its last screen: hc read $1" >&2
    return 1
  fi
  viewer="$(sj_host).$$"
  sj_hc label "$1" "sj.viewer=$viewer" >/dev/null 2>&1
  # A closed terminal hangs the attach up: take the mark back on the way out.
  local unmark; unmark="$(printf '%q label %q sj.viewer= >/dev/null 2>&1' sj_hc "$1")"
  # shellcheck disable=SC2064  # expanded now on purpose
  trap "$unmark; exit 129" HUP
  # shellcheck disable=SC2064
  trap "$unmark; exit 143" TERM
  sj_hc attach "$1"; rc=$?
  trap - HUP TERM
  # Another viewer may have come and gone meanwhile; only our own mark is ours to take back.
  [ "$(sjk_hc_get "$1" | jq -r '.labels["sj.viewer"] // ""')" = "$viewer" ] &&
    sj_hc label "$1" sj.viewer= >/dev/null 2>&1
  return "$rc"
}

sjk_attach() {  # sjk_attach <group> — put this terminal on it. Never returns.
  sjk_view "$1"; exit $?
}

sjk_attach_hint() {  # sjk_attach_hint <group> — the command a person types to get there
  printf 'sj attach %s' "$1"
}

sjk_capture() {  # sjk_capture <place> [all] — its screen; with "all", the history too
  if [ "${2:-}" = all ]; then sj_hc read "$1" --lines 10000 2>/dev/null
  else sj_hc read "$1" 2>/dev/null; fi
}

sjk_close() {  # sjk_close <place> — end its program, then remove the terminal
  sj_hc kill "$1" >/dev/null 2>&1
  local _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(sjk_hc_get "$1" | jq -r '.state' 2>/dev/null)" = live ] || break
    sleep 0.5
  done
  sj_hc rm "$1" >/dev/null 2>&1
}

# sjk_strays <now> — TSV <place> <group> <idle seconds> <exit line>: finished sj-* terminals nobody
# looks at, oldest first. hc keeps a finished terminal and its screen until it is removed.
sjk_strays() {
  local now="${1:-$(date +%s)}"
  sjk_hc_each --all | jq -r --argjson now "$now" '
    select(.state != "live" and ((.name // "") | startswith("sj-")) and (.labels["sj.viewer"] // "") == "")
    | [.address, .name, ($now - ((.finished_ms // ($now * 1000)) / 1000 | floor)),
       "[scrubjay] \(.labels["sj.harness"] // "the agent") ended: \(.reason // "exited")\(if .exit_code == null then "" else " with status \(.exit_code)" end)"]
    | @tsv' 2>/dev/null | sort -t "$(printf '\t')" -k3,3nr
}

# sjk_groups — TSV <created epoch> <group> <attached 0|1> <cwd>: this keeper's live sj-* groups
sjk_groups() {
  sjk_hc_each | jq -r 'select((.name // "") | startswith("sj-"))
    | [((.created_ms // 0) / 1000 | floor | tostring), .name,
       (if (.labels["sj.viewer"] // "") == "" then "0" else "1" end), (.cwd // "")] | @tsv' 2>/dev/null
}

# sjk_group_name <name> — a group name hc accepts: 1-32 of a-z 0-9 - _, room left for a -N
sjk_group_name() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-' | cut -c1-28; }

# sjk_hc_space <folder> — the Herdr app space a kept agent in that folder shows in: one per folder, the
# agents in it one tab each. The app shows only terminals labelled herdr.space; an id it does not know
# becomes a new space named after the folder. No `/` in it: the app reads `<machine>/` as a prefix.
# SCRUBJAY_HC_APP=off leaves kept agents out of the app (a closed pane or tab there ends its agent).
sjk_hc_space() {
  local d; d="$(sj_realpath "$1" 2>/dev/null)"; [ -n "$d" ] || d="$1"   # a symlinked folder: one space
  printf 'sj-%s-%s' "$(printf '%s' "${d##*/}" | tr -c 'A-Za-z0-9._-' '_')" "$(printf '%s' "$d" | cksum | cut -d' ' -f1)"
}

# sjk_start <group> <attach 0|1> <harness> -- <argv…> — run argv in a new kept terminal of that name,
# in this folder; with attach 1, put this terminal on it until the person detaches. Never a child of
# the terminal it was started from (hc would end it with its parent) unless SJK_PARENT names one, and
# then one that outlives it. No notes typed into either.
sjk_start() {
  local g="$1" attach="$2" h="$3" parent=(--no-parent) app=(); shift 3; [ "${1:-}" = -- ] && shift
  # A task agent (sj ctl run, from inside hc): the caller's child, so Herdr shows it under the
  # caller's tab, and --outlive-parent so it is never ended with it. It needs no space of its own.
  if [ -n "${SJK_PARENT:-}" ]; then parent=(--parent "$SJK_PARENT" --outlive-parent)
  elif [ "${SCRUBJAY_HC_APP:-on}" != off ]; then app=(--label "herdr.space=$(sjk_hc_space "$PWD")"); fi
  sj_hc run --bg --keep "${parent[@]}" --no-notify --name "$g" --cwd "$PWD" \
    --label "sj.harness=$h" --label "sj.host=$(sj_host)" "${app[@]+"${app[@]}"}" -- "$@" >/dev/null 2>&1 || return 1
  [ "$attach" = 1 ] || return 0
  sjk_view "$g"
  return 0
}

sjk_detach_keys() { printf 'the detach key in ~/.config/herdr-core/config.toml (ctrl+\\ by default)'; }

# Steering (bin/sj.sh ctl). A send goes in only while the agent is at its prompt: hc's status idle,
# or done (its turn ended, nobody has looked yet). hc's own guard stays on: without --force it never
# types into a blocked terminal (a permission dialog), and it holds a send while a human types.
# `--if idle` alone is not enough: it refuses done, the state after every finished turn.
# 0 sent, 9 refused (not at its prompt), else hc's own failure; the reason on stderr.
sjk_send() {  # sjk_send <place> <text> [wait-seconds] — with a wait: until the turn it started ends
  local st out rc
  st="$(sjk_hc_get "$1" | jq -r '.status.state // "unknown"' 2>/dev/null)"
  case "$st" in
    idle|done) ;;
    *) echo "scrubjay: $1 is $st, not at its prompt: nothing was typed" >&2; return 9 ;;
  esac
  if [ -n "${3:-}" ]; then out="$(sj_hc send --wait --timeout "$3" --json "$1" "$2" 2>&1)"; rc=$?
  else out="$(sj_hc send --json "$1" "$2" 2>&1)"; rc=$?; fi
  [ "$rc" = 0 ] || printf '%s\n' "$out" >&2
  return "$rc"
}
sjk_wait() {  # sjk_wait <place> <seconds> — until it stops working; its state as JSON on stdout
  sj_hc wait "$1" --timeout "$2" --json
}
sjk_interrupt() { sj_hc interrupt "$1" --json; }   # sjk_interrupt <place> — the agent's stop key
