#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Stray agents: the sessions bin/sj-keep.sh kept alive and nobody came back to. Each holds a few
# hundred MB, and a box that runs out of memory resets. This finds them, saves what only exists in
# the running process, and then stops them.
#
#   usage: sj-reap.sh ls                 every agent process here, its idle age and what would happen
#          sj-reap.sh rows               the same as TSV, for bin/sj.sh: "agent" + the judged row, "empty" + an
#                                        exited pane (see judge and empties below)
#          sj-reap.sh run [--dry-run]    act on it (what cron runs every 15 minutes)
#          sj-reap.sh stop <sid> [reason]
#                                        stop one kept agent now, the way a reap does (screen saved,
#                                        published, stopped); never one that works or is attached.
#                                        `sj stop` and `sj ctl stop` call it
#          sj-reap.sh install|uninstall  the cron line
#
# Only agents inside an sj-* tmux session are ever touched. A plain terminal session is the user's.
# Never touched either: an attached session, a turn in progress or a permission prompt (the harness's
# own status), a background shell still running, or any write to the transcript, its subagents or its
# background tasks within the thresholds below.
#
# Strays, oldest first:
#   duplicate   the same conversation in more than one process (a resume while the first copy ran on).
#               The copies diverge and redo each other's work. Kept: the attached one, else one outside
#               tmux, else the newest. The rest go after SCRUBJAY_REAP_DUP_AFTER of quiet.
#   idle        detached and quiet for SCRUBJAY_REAP_AFTER; warned about at SCRUBJAY_REAP_WARN.
#   pressure    RAM available under SCRUBJAY_REAP_MEM_MIN % or swap over SCRUBJAY_REAP_SWAP_MAX % used:
#               idle ones go at the warning age, oldest first, until the pressure is gone.
#   task        a task agent (`sj ctl run`, <run>/tasks/<group>) whose turn has ended: after
#               SCRUBJAY_TASK_AFTER of quiet (default 30 min), or at once when the session that started
#               it is gone. A turn its starter did not send (hc's turn count beyond the prompts sj ctl
#               sent) means a person took it over: it stops being a task and is left alone.
#               Stopping a task removes its worktree too, when nothing in it is unsaved.
#
# Reaping one, in order: (1) the tmux pane's screen and scrollback, an unsent draft included, saved as
# <sid>/reaped-<time>.txt beside the transcript, which the relay carries with the session; (2) the
# session published the way /sjlog does, since SessionEnd will not fire; (3) SIGTERM, SIGKILL after
# SCRUBJAY_REAP_TERM_WAIT seconds, and the pane closed; (4) a line in <run>/reap.log naming the resume
# command, and SCRUBJAY_REAP_NOTIFY (a command, given the line as $1) when set.
#
# Empty panes too: an sj-* session whose agent already exited (killed from outside, e.g. by an OOM
# killer, or failed) is held open by sj-keep's "press Enter to close" so its last screen can be read.
# After SCRUBJAY_REAP_EMPTY_AFTER of no output (default 1 h) that screen is saved to
# <run>/reaped/<session>-<time>.txt and the pane closed. Detached ones only.
#
# SCRUBJAY_REAP (env or ~/.config/scrubjay/config): on (default) | warn (log, never stop) | off.
# Thresholds in seconds: SCRUBJAY_REAP_WARN=43200 (12 h), SCRUBJAY_REAP_AFTER=86400 (24 h),
# SCRUBJAY_REAP_DUP_AFTER=1800 (30 min).
set -uo pipefail

APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"
sj_load_config
sj_load_keeper || exit 1

MODE="${SCRUBJAY_REAP:-on}"
WARN="${SCRUBJAY_REAP_WARN:-43200}"
AFTER="${SCRUBJAY_REAP_AFTER:-86400}"
DUP_AFTER="${SCRUBJAY_REAP_DUP_AFTER:-1800}"
MEM_MIN="${SCRUBJAY_REAP_MEM_MIN:-15}"
SWAP_MAX="${SCRUBJAY_REAP_SWAP_MAX:-70}"
TERM_WAIT="${SCRUBJAY_REAP_TERM_WAIT:-30}"
EMPTY_AFTER="${SCRUBJAY_REAP_EMPTY_AFTER:-3600}"
TASK_AFTER="${SCRUBJAY_TASK_AFTER:-1800}"
MEMINFO="${SJ_REAP_MEMINFO:-/proc/meminfo}"
CRONTAB="${SJ_REAP_CRONTAB:-crontab}"
TASKS_ROOT="${SJ_REAP_TASKS_ROOT:-${TMPDIR:-/tmp}/claude-$(id -u)}"
RUN="$(sj_progress_dir)"
LOG="$RUN/reap.log"
REAP_TIDY=""
MARK="# scrubjay sj-reap"
NOW="$(date +%s)"
TAB="$(printf '\t')"

age() {  # age <seconds> -> 3d4h, 5h12m, 7m
  local s="$1"
  if [ "$s" -ge 86400 ]; then printf '%dd%dh' $((s / 86400)) $((s % 86400 / 3600))
  elif [ "$s" -ge 3600 ]; then printf '%dh%dm' $((s / 3600)) $((s % 3600 / 60))
  else printf '%dm' $((s / 60)); fi
}

# newest <path>… — the newest mtime (epoch) of any file under the paths, 0 when none
newest() {
  local p t best=0
  for p in "$@"; do
    [ -e "$p" ] || continue
    while IFS= read -r t; do t="${t%%.*}"; [ -n "$t" ] && [ "$t" -gt "$best" ] && best="$t"; done < <(
      find "$p" -maxdepth 3 -type f -printf '%T@\n' 2>/dev/null ||
      find "$p" -maxdepth 3 -type f -exec stat -f %m {} + 2>/dev/null)
  done
  printf '%s' "$best"
}

# pressure — 0 when memory is short (Linux /proc/meminfo; elsewhere never)
pressure() {
  [ -r "$MEMINFO" ] || return 1
  awk -v mmin="$MEM_MIN" -v smax="$SWAP_MAX" '
    /^MemTotal:/ {mt=$2} /^MemAvailable:/ {ma=$2} /^SwapTotal:/ {st=$2} /^SwapFree:/ {sf=$2}
    END { if (mt > 0 && ma * 100 / mt < mmin) exit 0
          if (st > 0 && (st - sf) * 100 / st > smax) exit 0
          exit 1 }' "$MEMINFO"
}

# shell_child <pid> — 0 when a shell runs under the agent (a background command; MCP servers are
# uv/python/node and do not count)
shell_child() {
  local kids k
  kids="$(ps -eo pid=,ppid= 2>/dev/null | awk -v p="$1" '$2 == p {print $1}')"
  for k in $kids; do
    case "$(ps -o comm= -p "$k" 2>/dev/null)" in bash|zsh|sh|dash|fish) return 0 ;; esac
    shell_child "$k" && return 0
  done
  return 1
}

# last_record <transcript> — the epoch of its newest record. Not the file's mtime: tools touch a
# transcript without adding to it (seen: a 4-day-idle session's file with today's mtime).
last_record() {
  tail -n 20 "$1" 2>/dev/null |
    jq -rs 'map(.timestamp? // empty | strings) | last // empty | sub("\\.[0-9]+"; "") | fromdateiso8601' 2>/dev/null |
    cut -d. -f1
}

started() { ps -o etimes= -p "$1" 2>/dev/null | tr -d ' ' || true; }   # seconds since start

# rows — one TSV line per live agent process ("-" where a field is empty):
#   sid pid state last session pane_id attached cwd transcript reg
# last = the newest sign of life: the process's own status change, the transcript's last record, a
# subagent or background-task write. reg = the process's own status change alone, which is what tells
# one copy of a conversation from another (they share the transcript).
rows() {
  local p h sid pid state epoch cwd line session pane attached t sdir last act rec
  p="$(sjk_places)"
  for h in $(sj_harnesses); do
    [ "$h" = claude ] || continue   # the only adapter whose registry lists processes, for now
    ( sj_load_adapter "$h" 2>/dev/null || exit 0
      declare -F sjh_live_sessions >/dev/null 2>&1 || exit 0
      sjh_live_sessions 2>/dev/null | while IFS="$TAB" read -r sid pid state epoch cwd; do
        kill -0 "$pid" 2>/dev/null || continue
        session="" pane="" attached=0
        if line="$(sj_keeper_place_of "$pid" "$p")"; then
          IFS="$TAB" read -r _ pane session attached <<<"$line"
          [ "$attached" -gt 0 ] 2>/dev/null && attached=1 || attached=0
        fi
        t="$(sjh_find_live_transcript "$cwd" "$sid" 2>/dev/null || true)"
        sdir=""; [ -n "$t" ] && sdir="$(dirname "$t")/$sid"
        act="$(newest ${sdir:+"$sdir"} "$TASKS_ROOT"/*/"$sid"/tasks)"
        rec=""; [ -n "$t" ] && rec="$(last_record "$t")"
        last="${epoch:-0}"
        [ "$act" -gt "$last" ] && last="$act"
        [ -n "$rec" ] && [ "$rec" -gt "$last" ] 2>/dev/null && last="$rec"
        # "-" for an empty field: read with a tab IFS folds consecutive tabs into one
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sid" "$pid" "$state" "$last" "${session:--}" "${pane:--}" "$attached" "${cwd:--}" "${t:--}" "${epoch:-0}"
      done )
  done
}

# judge <rows> — the rows with three columns appended: <idle> <verdict reap|warn|keep> <reason>, oldest first
judge() {
  local all="$1" sid pid state last session pane attached cwd t reg idle keeper verdict reason dupes task
  while IFS="$TAB" read -r sid pid state last session pane attached cwd t reg; do
    [ -n "$sid" ] || continue
    idle=$((NOW - last)); verdict=keep; reason=""
    # the keeper of a conversation held by several processes
    keeper=""; dupes="$(awk -F '\t' -v s="$sid" '$1 == s' <<<"$all")"
    if [ "$(printf '%s\n' "$dupes" | grep -c .)" -gt 1 ]; then
      keeper="$(awk -F '\t' '$7 == 1 {print $2; exit}' <<<"$dupes")"
      [ -n "$keeper" ] || keeper="$(awk -F '\t' '$5 !~ /^sj-/ {print $2; exit}' <<<"$dupes")"
      if [ -z "$keeper" ]; then
        local best="" bests="" d e
        for d in $(awk -F '\t' '{print $2}' <<<"$dupes"); do
          e="$(started "$d")"; e="${e:-999999999}"
          if [ -z "$bests" ] || [ "$e" -lt "$bests" ]; then best="$d"; bests="$e"; fi
        done
        keeper="$best"
      fi
    fi
    case "$session" in
      sj-*) ;;
      *) reason="not in an sj-keep session" ;;
    esac
    if [ -z "$reason" ]; then
      if   [ "$attached" = 1 ];      then reason="attached"
      elif [ "$state" != idle ];     then reason="$state"
      elif shell_child "$pid";       then reason="background shell running"
      elif [ -n "$keeper" ] && [ "$keeper" != "$pid" ]; then
        idle=$((NOW - reg))
        if [ "$idle" -ge "$DUP_AFTER" ]; then verdict=reap; reason="duplicate of pid $keeper, quiet $(age "$idle")"
        else reason="duplicate of pid $keeper, quiet $(age "$idle")"; fi
      elif task="$(task_verdict "$session" "$pane" "$idle" "$all")"; then
        verdict="${task%%$TAB*}"; reason="${task#*$TAB}"
      elif [ "$idle" -ge "$AFTER" ]; then verdict=reap; reason="idle $(age "$idle")"
      elif [ "$idle" -ge "$WARN" ];  then verdict=warn; reason="idle $(age "$idle"), reaped at $(age "$AFTER")"
      else reason="idle $(age "$idle")"
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sid" "$pid" "$state" "$last" "$session" "$pane" "$attached" "$cwd" "$t" "$reg" "$idle" "$verdict" "$reason"
  done <<<"$all" | sort -t "$TAB" -k11,11nr
}

# task_turns <place> — how many turns the agent has had, where the keeper counts them (hc); else empty
task_turns() { [ "$(sj_keeper)" = hc ] && sjk_hc_get "$1" | jq -r '.turn // empty' 2>/dev/null; }

# task_verdict <group> <place> <idle> <rows> — "<reap|keep>\t<reason>" for an idle task agent; 1 when
# <group> is no task (any more): the other rules apply
task_verdict() {
  local g="$1" place="$2" idle="$3" rows="$4" parent sent turns
  sj_task_get "$g" started >/dev/null || return 1
  sent="$(sj_task_get "$g" sent)"; turns="$(task_turns "$place")"
  if [ -n "$turns" ] && [ "$turns" -gt $(( ${sent:-0} + 1 )) ] 2>/dev/null; then
    mv -f "$(sj_task_file "$g")" "$(sj_task_file "$g").adopted" 2>/dev/null
    log "task $g: $turns turns, $((${sent:-0} + 1)) from its starter: a person took it over, kept as any agent"
    return 1
  fi
  parent="$(sj_task_get "$g" parent)"
  if [ -n "$parent" ] && ! awk -F '\t' -v s="$parent" '$1 == s {f = 1} END {exit !f}' <<<"$rows"; then
    printf 'reap\ttask done, its starter %s is gone' "${parent:0:8}"; return 0
  fi
  if [ "$idle" -ge "$TASK_AFTER" ]; then printf 'reap\ttask done, idle %s' "$(age "$idle")"
  else printf 'keep\ttask done %s ago, stopped at %s' "$(age "$idle")" "$(age "$TASK_AFTER")"; fi
}

# task_cleanup <group> — after a task agent stopped: its worktree and branch go when nothing in them is
# unsaved (no uncommitted change; no commit beyond its base unless pushed), else they stay and the log
# says where. Prints what it did.
task_cleanup() {
  local g="$1" wt repo base branch ahead
  sj_task_get "$g" started >/dev/null || return 0
  wt="$(sj_task_get "$g" worktree)"; repo="$(sj_task_get "$g" repo)"
  base="$(sj_task_get "$g" base)"; branch="$(sj_task_get "$g" branch)"
  rm -f "$(sj_task_file "$g")"
  [ -n "$wt" ] && [ -d "$wt" ] || return 0
  if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    echo "worktree kept, uncommitted changes: $wt"; return 0
  fi
  ahead="$(git -C "$wt" rev-list --count "$base..HEAD" 2>/dev/null || echo 1)"
  if [ "$ahead" != 0 ] && [ "$(git -C "$wt" rev-list --count '@{u}..HEAD' 2>/dev/null || echo x)" != 0 ]; then
    echo "worktree kept, $ahead unpushed commit(s) on $branch: $wt"; return 0
  fi
  git -C "$repo" worktree remove "$wt" 2>/dev/null || { echo "worktree kept, git could not remove it: $wt"; return 0; }
  [ "$ahead" = 0 ] && git -C "$repo" branch -q -D "$branch" 2>/dev/null
  echo "worktree removed: $wt"
}

log() { mkdir -p "$RUN" 2>/dev/null; printf '%s %s\n' "$(sj_epoch_stamp "$NOW")" "$1" >> "$LOG"; }
tell() {
  log "$1"
  [ -n "${SCRUBJAY_REAP_NOTIFY:-}" ] && sj_timeout 30 sh -c "$SCRUBJAY_REAP_NOTIFY \"\$1\"" _ "$1" >/dev/null 2>&1
  return 0
}

# still_reapable <pid> <pane_id> — re-read just before acting: idle in the harness's registry, detached
still_reapable() {
  local reg
  reg="$(sjh_config_dir 2>/dev/null)/sessions/$1.json"
  [ -f "$reg" ] && [ "$(jq -r '.status // "idle"' "$reg" 2>/dev/null)" = idle ] || return 1
  [ "$(sjk_attached "$2")" = 0 ]
}

reap() {  # reap <sid> <pid> <session> <pane> <cwd> <transcript> <reason> <idle>
  local sid="$1" pid="$2" session="$3" pane="$4" cwd="$5" t="$6" reason="$7" idle="$8" sdir cap=""
  [ "$t" = - ] && t=""
  sj_load_adapter claude 2>/dev/null || return 1
  still_reapable "$pid" "$pane" || { log "skipped $sid pid $pid: became active or attached"; return 1; }
  # (1) what only the screen holds
  if [ -n "$t" ]; then
    sdir="$(dirname "$t")/$sid"; mkdir -p "$sdir" 2>/dev/null
    cap="$sdir/reaped-$(date -u +%Y%m%dT%H%M%SZ).txt"
    { printf 'scrubjay sj-reap: host %s, pid %s, tmux %s, idle %s, %s\n' "$(sj_host)" "$pid" "$session" "$(age "$idle")" "$reason"
      printf 'resume: cd %s && claude --resume %s\n\n' "$cwd" "$sid"
      sjk_capture "$pane" all; } > "$cap"
    # (2) published as /sjlog would, so the row, the relay and memory are final
    if [ -n "${SJ_REAP_PUBLISH:-}" ]; then "$SJ_REAP_PUBLISH" "$sid" "$cwd" "$t"
    else
      jq -nc --arg s "$sid" --arg c "$cwd" --arg t "$t" '{session_id: $s, cwd: $c, transcript_path: $t}' |
        (cd "$cwd" 2>/dev/null || cd "$HOME" || exit 0; SCRUBJAY_HARNESS=claude sj_timeout 300 bash "$APP/hooks/log-session.sh" --detached) >/dev/null 2>&1
    fi
  fi
  # (3) stop it, then close the pane sj-keep would hold open on a non-zero exit
  kill -TERM "$pid" 2>/dev/null
  for _ in $(seq 1 "$TERM_WAIT"); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
  sjk_close "$pane"
  # (3b) a task agent's worktree
  local tidy; tidy="$(task_cleanup "$session")"; REAP_TIDY="$tidy"
  # (4) say so, with the way back
  tell "reaped $sid pid $pid ($session, $reason) — resume: cd $cwd && claude --resume $sid${cap:+ — screen: $cap}${tidy:+ — $tidy}"
}

# empties — TSV <place> <group> <idle> <exit line>: detached places whose agent already exited, oldest first
empties() { sjk_strays "$NOW"; }

close_empty() {  # close_empty <pane> <session> <idle> <exit line>
  local d cap
  d="$RUN/reaped"; mkdir -p "$d" 2>/dev/null
  cap="$d/$2-$(date -u +%Y%m%dT%H%M%SZ).txt"
  { printf 'scrubjay sj-reap: host %s, tmux %s, agent gone, no output for %s\n\n' "$(sj_host)" "$2" "$(age "$3")"
    sjk_capture "$1" all; } > "$cap"
  sjk_close "$1"
  log "closed empty $2 (${4#\[scrubjay\] }) — screen: $cap"
}

run() {  # run [--dry-run]
  local dry=0 all sid pid state last session pane attached cwd t reg verdict reason idle
  [ "${1:-}" = --dry-run ] && dry=1
  [ "$MODE" = off ] && { [ "$dry" = 1 ] && echo "SCRUBJAY_REAP is off"; return 0; }
  case "$MODE" in on|warn) ;; *) echo "sj-reap: SCRUBJAY_REAP='$MODE' is not on|warn|off" >&2; return 2 ;; esac
  sj_has jq || return 0
  # one run at a time (cron every 15 min, a reap waits up to TERM_WAIT per process)
  mkdir -p "$RUN" 2>/dev/null
  if ! mkdir "$RUN/reap.lock" 2>/dev/null; then
    [ -n "$(find "$RUN/reap.lock" -maxdepth 0 -mmin +60 2>/dev/null)" ] || return 0
    rmdir "$RUN/reap.lock" 2>/dev/null; mkdir "$RUN/reap.lock" 2>/dev/null || return 0
  fi
  trap 'rmdir "$RUN/reap.lock" 2>/dev/null' EXIT
  all="$(judge "$(rows)")"
  local under=1; pressure && under=0
  while IFS="$TAB" read -r sid pid state last session pane attached cwd t reg idle verdict reason; do
    [ -n "$sid" ] || continue
    if [ "$verdict" = warn ] && [ "$under" = 0 ]; then
      verdict=reap; reason="memory pressure, $reason"
    fi
    case "$verdict" in
      reap)
        if [ "$dry" = 1 ] || [ "$MODE" = warn ]; then
          echo "would reap $sid pid $pid ($session, $reason)"
          [ "$MODE" = warn ] && [ "$dry" = 0 ] && warn_once "$sid" "$pid" "would reap $sid pid $pid ($session, $reason) — SCRUBJAY_REAP=warn"
        else
          reap "$sid" "$pid" "$session" "$pane" "$cwd" "$t" "$reason" "$idle"
          # re-check after each pressure reap: stop once it is gone
          case "$reason" in "memory pressure"*) pressure || under=1 ;; esac
        fi ;;
      warn)
        if [ "$dry" = 1 ]; then echo "would warn $sid pid $pid ($session, $reason)"
        else warn_once "$sid" "$pid" "stray $sid pid $pid ($session, $reason) — attach: $(sjk_attach_hint "$session")"; fi ;;
    esac
  done <<<"$all"
  # task agents that ended another way (closed in Herdr, crashed): their record and worktree
  local f g tidy
  for f in "$(sj_progress_dir)"/tasks/*; do
    [ -f "$f" ] || continue
    g="$(basename "$f")"; case "$g" in *.adopted) continue ;; esac
    awk -F '\t' -v g="$g" '$5 == g {f = 1} END {exit !f}' <<<"$all" && continue
    sjk_has "$g" 2>/dev/null && continue
    [ $((NOW - $(sj_task_get "$g" started || echo "$NOW"))) -ge 300 ] || continue   # not one still starting
    if [ "$dry" = 1 ] || [ "$MODE" = warn ]; then echo "would tidy ended task $g"
    else tidy="$(task_cleanup "$g")"; log "task $g ended without a reap${tidy:+ — $tidy}"; fi
  done
  local epane esession eidle eline
  while IFS="$TAB" read -r epane esession eidle eline; do
    [ -n "$epane" ] && [ "$eidle" -ge "$EMPTY_AFTER" ] || continue
    if [ "$dry" = 1 ] || [ "$MODE" = warn ]; then echo "would close empty $esession (${eline#\[scrubjay\] })"
    else close_empty "$epane" "$esession" "$eidle" "$eline"; fi
  done < <(empties)
}

warn_once() {  # warn_once <sid> <pid> <line> — once per process, not every 15 minutes
  local f="$RUN/reap.warned"
  grep -qx "$1 $2" "$f" 2>/dev/null && return 0
  printf '%s %s\n' "$1" "$2" >> "$f"
  tell "$3"
}

ls_cmd() {
  local all sid pid state last session pane attached cwd t reg idle verdict reason v
  all="$(judge "$(rows)")"
  [ -n "$all" ] || [ -n "$(empties)" ] || { echo "no agent processes on $(sj_host)"; return 0; }
  printf '%-8s %-8s %-30s %-8s %-7s %s\n' SESSION PID TMUX STATE IDLE VERDICT
  while IFS="$TAB" read -r sid pid state last session pane attached cwd t reg idle verdict reason; do
    [ -n "$sid" ] || continue
    [ "$attached" = 1 ] && session="$session*"
    printf '%-8s %-8s %-30s %-8s %-7s %s\n' "${sid:0:8}" "$pid" "$session" "$state" "$(age "$idle")" "$verdict: $reason"
  done <<<"$all"
  local epane esession eidle eline
  while IFS="$TAB" read -r epane esession eidle eline; do
    [ -n "$epane" ] || continue
    if [ "$eidle" -ge "$EMPTY_AFTER" ]; then v="close"; else v="keep (closes at $(age "$EMPTY_AFTER"))"; fi
    printf '%-8s %-8s %-30s %-8s %-7s %s\n' "-" "-" "$esession" "exited" "$(age "$eidle")" "$v: ${eline#\[scrubjay\] }"
  done < <(empties)
  pressure && echo "memory pressure: idle sessions go at $(age "$WARN") instead of $(age "$AFTER")"
  echo "mode: SCRUBJAY_REAP=$MODE   (* = attached)"
}

cron_line() { printf '*/15 * * * * PATH=%s bash %s run >/dev/null 2>&1 %s' "$PATH" "$APP/bin/sj-reap.sh" "$MARK"; }

# rows_cmd — what ls shows, for a program: bin/sj.sh (`sj ls`) builds its table on it, so there is one
# reading of "which agent runs in which pane" and not two that drift apart.
# stop <sid> [reason] — one agent, on request (bin/sj.sh stop). The verdict is the caller's; the
# safety rules are the reaper's own: kept somewhere, idle, nobody attached (re-read in reap).
stop_cmd() {
  local want="${1:-}" why="${2:-stopped on request}" sid pid state last session pane attached cwd t reg
  [ -n "$want" ] || { echo "usage: sj-reap.sh stop <sid> [reason]" >&2; return 2; }
  while IFS="$TAB" read -r sid pid state last session pane attached cwd t reg; do
    [ "$sid" = "$want" ] || continue
    if [ "$session" = - ]; then
      echo "sj stop: ${sid:0:8} runs outside any kept session (pid $pid): stop it where it runs" >&2; return 1
    fi
    if [ "$attached" -gt 0 ] 2>/dev/null; then
      echo "sj stop: ${sid:0:8} has someone attached ($session): not stopped" >&2; return 1
    fi
    if reap "$sid" "$pid" "$session" "$pane" "$cwd" "$t" "$why" "$((NOW - ${last:-$NOW}))"; then
      echo "sj stop: stopped ${sid:0:8} ($session) — resume: cd $cwd && claude --resume $sid${REAP_TIDY:+ — $REAP_TIDY}"; return 0
    fi
    echo "sj stop: ${sid:0:8} is working or was just attached: not stopped (sj ctl wait ${sid:0:8}, then again)" >&2
    return 1
  done < <(rows)
  echo "sj stop: no agent process of ${want:0:8} here" >&2
  return 1
}

rows_cmd() {
  local all
  all="$(judge "$(rows)")"
  [ -n "$all" ] && printf '%s\n' "$all" | sed "s/^/agent$TAB/"
  empties | sed "s/^/empty$TAB/"
  return 0
}

case "${1:-}" in
  ls) ls_cmd ;;
  rows) rows_cmd ;;
  run) shift; run "$@" ;;
  stop) shift; stop_cmd "$@" ;;
  install)
    sj_has "$CRONTAB" || { echo "sj-reap: no crontab here; run 'sj-reap.sh run' from your scheduler instead" >&2; exit 1; }
    { "$CRONTAB" -l 2>/dev/null | grep -vF "$MARK"; cron_line; echo; } | "$CRONTAB" - && echo "sj-reap: every 15 minutes (crontab -l)" ;;
  uninstall)
    sj_has "$CRONTAB" || exit 0
    "$CRONTAB" -l 2>/dev/null | grep -vF "$MARK" | "$CRONTAB" - && echo "sj-reap: cron line removed" ;;
  -h|--help|'') awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0" | sed -n '4,40p' ;;
  *) echo "sj-reap: unknown command '$1' (ls, rows, run, stop, install, uninstall)" >&2; exit 2 ;;
esac
