#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# sj: one front door for finding a session and getting back into it, wherever it runs.
#
#   usage: sj [pick] [--all] [--live]            a picker: this project's sessions, live and past, on
#                                                every machine; Enter takes you back into the chosen one
#          sj ls                                 every agent on every machine, and its state
#          sj attach <tmux-name|sid|sid8>        back into a running one: tmux here, over ssh elsewhere
#          sj resume [--force] <sid|sid8> [claude args…]
#                                                continue one, by whichever path fits (it says which)
#          sj view [<sid|sid8>|<project>]        the session map in a browser, on that session or project
#          sj where <sid|sid8>                   the tmux session holding it here (for scripts and ssh)
#          sj job …                              scheduled agent runs (bin/sj-job.sh; sj job help)
#          sj shots [N] [--paths]                the newest screenshots here (bin/sj-shots.sh)
#          sj link <path>…                       a file's or folder's Nextcloud address (as /sjview)
#          sj ctl ls|read|wait|send|interrupt|run|stop …
#                                                agents steering agents here, by session id (sj ctl help)
#          sj stop <sid|sid8>                    save its screen, publish it, stop it (never a working
#                                                or attached one)
#          sj offer                              at an SSH login: an agent a push was sent for, still
#                                                waiting and detached? attach with one Enter
#          sj help
#
# States: working (mid-turn), waiting (at a permission prompt), idle (its turn is over), ended (closed
# cleanly), exited (the process went without SessionEnd, or sj-keep holds the pane of an agent that
# exited), reaped (stopped by bin/sj-reap.sh).
#
# Before this, getting back to a session took one of six commands, and choosing the right one meant
# knowing where the agent was: `tmux attach` (still running, detached), `claude -c` or `claude
# --resume <sid>` (stopped, here), `claude resume <sid>` or /sjresume (recorded on another machine),
# and `sj-reap.sh ls` (what is running at all). Picking wrong is not harmless: a resume while the
# first copy still runs loads the conversation into a second process, and the two diverge. sj wraps
# all of them and makes that choice from what scrubjay already knows.
#
# Where the knowledge comes from:
#   here       the harness's registry of live processes joined with tmux panes, exactly as
#              bin/sj-reap.sh reads it (`sj-reap.sh rows`), so the reaper and sj never disagree about
#              which agent sits in which pane. Plus this machine's leases (<run>/live/*.lease) for
#              sessions that ended (cleanly) or exited (the process went without saying so).
#   elsewhere  the leases other hosts relayed into the archive, <archive>/<host>/live/*.lease, the
#              ones /sjview reads. They are snapshots from that host's last publish: no process there
#              can be asked from here, so `sj ls` says "as of <time>" rather than pretend.
#   reaped     <run>/reap.log, where bin/sj-reap.sh names every agent it stopped.
#   topics     the catalogue (logs/<host>.log), via sj_log_catalogue.
#
# `sj resume` takes the first of these that applies, and says which:
#   1. running here in tmux            attach to it (a second copy would diverge)
#   2. running on another host         offer: attach there over ssh, or hand it off anyway
#   3. stopped, transcript here        cd <its folder> && claude --resume <sid>
#   4. not on this machine             the cross-machine hand-off, bin/sj-claude-resume.sh
# It never starts a second copy of a live session without --force. Running here outside tmux (a
# plain terminal) is refused too: there is nothing to attach to, and the other copy is real.
#
# Other hosts are reached by their SSH config alias. SCRUBJAY_SSH_HOSTS="host=alias …" names them
# when the alias differs from the scrubjay host name; otherwise the host name counts as an alias
# when `ssh -G` shows a Host stanza for it (a HostName other than the name itself). With neither,
# sj prints what to run on that host and stops: an ssh to a guessed name is worse than no ssh.
#
# SCRUBJAY_SJ_RECENT (seconds, default 86400): how far back `sj ls` shows ended and exited sessions.
set -uo pipefail

APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"
sj_load_config
sj_load_keeper 2>/dev/null

TMUX_BIN="${SJ_KEEP_TMUX:-tmux}"              # tests point these at stubs
SSH_BIN="${SJ_SSH:-ssh}"
CLAUDE_BIN="${SCRUBJAY_CLAUDE_BIN:-claude}"
RECENT="${SCRUBJAY_SJ_RECENT:-86400}"
LEASE_MAX=604800                              # a host deletes its own leases at 7 days (sj-live.sh)
RUN="$(sj_progress_dir)"
NOW="$(date +%s)"
TAB="$(printf '\t')"
ME="$(sj_host)"

say() { echo "sj: $*" >&2; }

age() {  # age <seconds> -> 3d4h, 5h12m, 7m (sj-reap's format)
  local s="$1"
  [ "$s" -lt 0 ] 2>/dev/null && s=0
  if [ "$s" -ge 86400 ]; then printf '%dd%dh' $((s / 86400)) $((s % 86400 / 3600))
  elif [ "$s" -ge 3600 ]; then printf '%dh%dm' $((s / 3600)) $((s % 3600 / 60))
  else printf '%dm' $((s / 60)); fi
}

stamp() {  # stamp <epoch> -> HH:MM today, else YYYY-MM-DD HH:MM
  local s; s="$(sj_epoch_stamp "$1")"
  if [ "${s%% *}" = "$(sj_epoch_ymd "$NOW")" ]; then printf '%s' "${s#* }"; else printf '%s' "$s"; fi
}

is_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac; }
# A session id as typed: at least 4 characters of one (a shorter prefix matches half the catalogue)
is_sid() { is_id "$1" && [ "${#1}" -ge 4 ]; }

# The archive on this filesystem, resolved the way bin/sj-view.sh does: the NAS mount, or the git
# backend's clone. rsync-wg hosts have none (their relay key is write-only), so they see only here.
archive_root() {
  local c="${SCRUBJAY_LOCAL_CHATS:-}"
  if [ -z "$c" ] && [ "${SCRUBJAY_TRANSCRIPT_BACKEND:-}" = git ]; then
    c="$(sj_chats)"; [ -n "$c" ] && [ -d "$c/.git" ] || c=""
  fi
  [ -n "$c" ] && [ -d "$c" ] && printf '%s' "$c"
}

# leases <dir> — TSV <sid> <state> <ts> <cwd> <pid> <start>, one per readable *.lease in <dir>.
# One jq over all of them; a file that is not a lease (a relay probe, a half-written one) is skipped.
leases() {
  local f
  for f in "$1"/*.lease; do [ -f "$f" ] && { cat "$f"; echo; }; done |
    jq -rR 'fromjson? | select(type == "object" and (.sid | type) == "string" and .sid != "")
      | [.sid, (.state // "idle"), (.ts | if type == "number" then floor else 0 end | tostring), (.cwd // "" | if . == "" then "-" else . end),
         (.pid // "" | tostring | if . == "" then "-" else . end), (.start // "" | if . == "" then "-" else . end)]
      | @tsv' 2>/dev/null
}

# collect — every session sj knows of, TSV:
#   <src here|relay> <host> <sid|-> <state> <ts> <tmux|-> <attached 0|1> <cwd|-> <pid|->
# ts is the newest sign of life (here: sj-reap's reading; relayed: the lease's own time).
collect() {
  local kind a b c d e f g h rest live="" sid state ts cwd pid start cur root dir host
  while IFS="$TAB" read -r kind a b c d e f g h rest; do
    case "$kind" in
      agent)  # sid pid state last session pane attached cwd …
        printf 'here\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ME" "$a" "$c" "$d" "$e" "$g" "$h" "$b"
        live="$live $a" ;;
      empty)  # pane session idle line: sj-keep holds the pane of an agent that exited
        printf 'here\t%s\t-\texited\t%s\t%s\t0\t-\t-\n' "$ME" "$((NOW - ${c:-0}))" "$b" ;;
    esac
  done < <(SJ_KEEP_TMUX="$TMUX_BIN" bash "$APP/bin/sj-reap.sh" rows 2>/dev/null)
  # This machine's leases: what the registry no longer lists. A lease still saying working/idle
  # whose process is gone (or is a stranger: pids come round again) is a session that exited
  # without SessionEnd; one whose process is still there is another harness's live session.
  while IFS="$TAB" read -r sid state ts cwd pid start; do
    case " $live " in *" $sid "*) continue ;; esac
    if [ "$state" != ended ] && [ "$pid" != - ] && kill -0 "$pid" 2>/dev/null; then
      cur="$(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//; s/ *$//')"
      if [ "$start" = - ] || [ "$start" = "$cur" ]; then
        printf 'here\t%s\t%s\t%s\t%s\t-\t0\t%s\t%s\n' "$ME" "$sid" "$state" "$ts" "$cwd" "$pid"
        continue
      fi
    fi
    [ $((NOW - ts)) -lt "$RECENT" ] || continue
    [ "$state" = ended ] || state=exited
    printf 'here\t%s\t%s\t%s\t%s\t-\t0\t%s\t-\n' "$ME" "$sid" "$state" "$ts" "$cwd"
  done < <(leases "$RUN/live")
  root="$(archive_root)" || return 0
  for dir in "$root"/*/live; do
    [ -d "$dir" ] || continue
    host="$(basename "$(dirname "$dir")")"
    [ "$host" = "$ME" ] && continue          # our own relayed copy: the live reading above is better
    is_id "${host//./}" || continue
    while IFS="$TAB" read -r sid state ts cwd pid start; do
      if [ "$state" = ended ]; then [ $((NOW - ts)) -lt "$RECENT" ] || continue
      else [ $((NOW - ts)) -lt "$LEASE_MAX" ] || continue; fi
      printf 'relay\t%s\t%s\t%s\t%s\t-\t0\t%s\t-\n' "$host" "$sid" "$state" "$ts" "$cwd"
    done < <(leases "$dir")
  done
}

live_state() { case "$1" in working|waiting|idle) return 0 ;; esac; return 1; }

topics() { sj_log_catalogue 2>/dev/null | cut -f3,5; }   # TSV <sid> <topic>

# reaped — TSV <stamp> <sid> <tmux> <reason> <cwd>, the newest line per session, newest first
reaped() {
  [ -f "$RUN/reap.log" ] || return 0
  grep -F ' reaped ' "$RUN/reap.log" 2>/dev/null |
    sed -n "s/^\([0-9-]* [0-9:]*\) reaped \([A-Za-z0-9_-]*\) pid [0-9]* (\([^,]*\), \(.*\)) — resume: cd \(.*\) && claude --resume .*/\1$TAB\2$TAB\3$TAB\4$TAB\5/p" |
    awk -F '\t' '{ line[NR] = $0; sid[NR] = $2 } END { for (i = NR; i > 0; i--) if (!seen[sid[i]]++) print line[i] }'
}

# ── sj ls ──────────────────────────────────────────────────────────────────────────────────────────
cmd_ls() {
  local rows src host sid state ts tmux att cwd pid rank col root top gone
  rows="$(collect)"
  root="$(archive_root)"
  top="$(mktemp)"; topics > "$top"
  gone="$(reaped | cut -f2)"
  {
    while IFS="$TAB" read -r src host sid state ts tmux att cwd pid; do
      [ -n "$src" ] || continue
      # its SessionEnd came from the reaper's SIGTERM: say so, the section below has the way back
      [ "$src$state" = hereended ] && grep -qxF "$sid" <<<"$gone" && state=reaped
      if [ "$src" = relay ]; then col="as of $(stamp "$ts")"
      elif [ "$tmux" != - ]; then col="$tmux"; [ "$att" = 1 ] && col="$col*"
      elif live_state "$state"; then col="(no tmux)"
      else col="-"; fi
      if live_state "$state"; then [ "$src" = here ] && rank=0 || rank=1; else rank=2; fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rank" "$ts" "$host" "$sid" "$state" "$(age $((NOW - ts)))" "$col" \
        "$([ "$cwd" = - ] && echo - || basename "$cwd")"
    done <<<"$rows"
  } | sort -t "$TAB" -k1,1n -k2,2nr | awk -F '\t' -v topics="$top" '
    BEGIN { while ((getline l < topics) > 0) { split(l, f, "\t"); t[f[1]] = f[2] } }
    NR == 1 { printf "%-10s %-8s %-8s %-7s %-30s %-20s %s\n", "HOST", "SID", "STATE", "IDLE", "TMUX", "FOLDER", "TOPIC" }
    { printf "%-10s %-8s %-8s %-7s %-30s %-20s %s\n", $3, substr($4, 1, 8), $5, $6, substr($7, 1, 30), substr($8, 1, 20),
        substr(($4 in t) ? t[$4] : "", 1, 50) }
    END { if (NR == 0) print "no sessions known, here or relayed" }'
  rm -f "$top"
  echo "* attached   as of: a relayed snapshot from that host's last publish, its process not checked"
  [ -n "$root" ] || echo "(no archive on this machine: other hosts are not shown)"
  local stamp_ sid_ tmux_ reason cwd_ shown=0
  while IFS="$TAB" read -r stamp_ sid_ tmux_ reason cwd_; do
    [ -n "$sid_" ] || continue
    awk -F '\t' -v s="$sid_" '$1 == "here" && $3 == s && ($4 == "working" || $4 == "waiting" || $4 == "idle") {f=1} END {exit !f}' <<<"$rows" && continue
    [ "$shown" = 0 ] && printf '\nstopped by sj-reap (its screen was saved first):\n'
    printf '  %-16s %-8s %-28s %-24s sj resume %s\n' "$stamp_" "${sid_:0:8}" "${tmux_:0:28}" "${reason:0:24}" "${sid_:0:8}"
    printf '  %-16s %s\n' "" "(cd $(sj_pretty_path "$cwd_") && claude --resume $sid_)"
    shown=$((shown + 1)); [ "$shown" -ge 5 ] && break
  done < <(reaped)
  printf '\nattach: sj attach <tmux-name|sid8>   resume: sj resume <sid8>\n'
}

# ── sj rows: what the picker reads ────────────────────────────────────────────────────────────────
# K <keeper>                                                         where agents are kept here (first)
# L <src> <host> <sid> <state> <ts> <tmux> <attached> <cwd> <pid>   collect's rows, reaped marked
# C <ts> <host> <sid> <cwd> <topic> <harness> <summary>             the catalogue, newest first
cmd_rows() {
  local gone src host sid state ts tmux att cwd pid
  gone="$(reaped | cut -f2)"
  printf 'K\t%s\n' "$(sj_keeper)"   # where agents are kept here: the picker attaches accordingly
  while IFS="$TAB" read -r src host sid state ts tmux att cwd pid; do
    [ -n "$src" ] || continue
    [ "$src$state" = hereended ] && grep -qxF "$sid" <<<"$gone" && state=reaped
    printf 'L\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$src" "$host" "$sid" "$state" "$ts" "$tmux" "$att" "$cwd" "$pid"
  done < <(collect)
  sj_log_catalogue 2>/dev/null | sed 's/^/C\t/'
}

cmd_pick() {
  command -v python3 >/dev/null 2>&1 || { say "the picker needs python3; sj ls lists the sessions"; return 1; }
  exec python3 "$APP/bin/sj-pick.py" "$@"
}

# The project of the folder sj runs in, as the map's lanes name one: the last part of a session's
# folder. The first that has sessions of: this folder, the ones above it up to its git repository's
# top (else up to, not including, $HOME), then the repository's own name, which a worktree shares.
here_project() {
  local names d top="" common="" name
  names="$(sj_log_catalogue 2>/dev/null | awk -F '\t' '{ sub(/\/+$/, "", $4); sub(/.*\//, "", $4); print $4 }' | sort -u)"
  if top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    common="$(git rev-parse --git-common-dir 2>/dev/null)"   # relative to here on older git: made absolute
    common="$(cd "$common" 2>/dev/null && pwd -P)"
  fi
  d="$(pwd -P)"
  while [ -n "$d" ] && [ "$d" != / ]; do
    [ -z "$top" ] && [ "$d" = "$(cd "$HOME" 2>/dev/null && pwd -P)" ] && break
    name="$(basename "$d")"
    grep -qxF -- "$name" <<<"$names" && { printf '%s\n' "$name"; return 0; }
    [ -n "$top" ] && [ "$d" = "$(cd "$top" && pwd -P)" ] && break
    d="$(dirname "$d")"
  done
  case "$common" in
    "")     return 0 ;;
    */.git) name="$(basename "$(dirname "$common")")" ;;
    *)      name="$(basename "${common%.git}")" ;;
  esac
  grep -qxF -- "$name" <<<"$names" && printf '%s\n' "$name"
  return 0
}

# sj view [<sid|sid8>|<project>] — bin/sj-view.sh, opened on a session when given (part of) its id;
# alone, on the project of the folder it runs in, as `sj` opens the picker there
cmd_view() {
  local want="${1:-}" sid
  [ -n "$want" ] && [ "${want#-}" = "$want" ] && shift || want=""
  if [ -n "$want" ] && is_sid "$want" && sid="$(pick "$want" "$(collect)")" && [ -n "$sid" ]; then
    exec bash "$APP/bin/sj-view.sh" start --sid "$sid" "$@"
  fi
  [ -n "$want" ] || want="$(here_project)"
  exec bash "$APP/bin/sj-view.sh" start ${want:+"$want"} "$@"
}

# ── resolving what the user typed ────────────────────────────────────────────────────────────────
# Every session id sj could mean: the ones in <rows>, this machine's transcripts, the catalogue.
# A prefix (the 8-character handle sj_session_handle gives a Claude id, or more) matches the way it
# does for bin/sj-claude-resume.sh; several distinct sessions are listed, never guessed between.
# What nobody here knows is passed on whole: sj_archive_resolve, behind sj-resume.sh, asks the archive.
resolve() {  # resolve <want> <rows> — the matching full ids, one per line
  local want="$1" proj
  proj="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
  { printf '%s\n' "$2" | cut -f3
    find "$proj" -mindepth 2 -maxdepth 2 -type f -name "$want*.jsonl" 2>/dev/null | sed 's#.*/##; s#\.jsonl$##'
    sj_log_catalogue 2>/dev/null | cut -f3
  } | awk -v p="$want" 'length($0) >= length(p) && index(tolower($0), tolower(p)) == 1 && $0 != "-"' | sort -u
}

ambiguous() {  # ambiguous <want> <ids> <rows>
  local s row cat n=0
  cat="$(sj_log_catalogue 2>/dev/null)"
  say "'$1' matches $(printf '%s\n' "$2" | grep -c .) sessions, give more of the id:"
  while IFS= read -r s; do
    [ "$((n += 1))" -gt 12 ] && { echo "    … and $(( $(printf '%s\n' "$2" | grep -c .) - 12 )) more" >&2; break; }
    row="$(awk -F '\t' -v s="$s" '$3 == s {print $2 " " $4 " " $8; exit}' <<<"$3")"
    [ -n "$row" ] || row="$(awk -F '\t' -v s="$s" '$3 == s {print $2 " " $1 " " $4; exit}' <<<"$cat")"
    printf '    %-36s  %s  %s\n' "$s" "${row:-(a transcript here)}" \
      "$(awk -F '\t' -v s="$s" '$3 == s {print substr($5, 1, 48); exit}' <<<"$cat")" >&2
  done <<<"$2"
}

# pick <want> <rows> — the one full id, or "" for an id nobody here knows (the archive may); 2 when
# ambiguous (called in $(…), so the caller returns it)
pick() {
  local ids n
  ids="$(resolve "$1" "$2")"
  n="$(printf '%s' "$ids" | grep -c . || true)"
  if [ "$n" -gt 1 ]; then ambiguous "$1" "$ids" "$2"; return 2; fi
  printf '%s' "$ids"
}

# ── getting in ──────────────────────────────────────────────────────────────────────────────────────

ssh_alias() {  # ssh_alias <host> — the SSH config alias that reaches <host>, or 1
  local pair hn
  for pair in ${SCRUBJAY_SSH_HOSTS:-}; do
    [ "${pair%%=*}" = "$1" ] && [ -n "${pair#*=}" ] && { printf '%s' "${pair#*=}"; return 0; }
  done
  sj_has "$SSH_BIN" || return 1
  hn="$("$SSH_BIN" -G "$1" 2>/dev/null | awk '/^hostname / {print $2; exit}')"
  [ -n "$hn" ] && [ "$hn" != "$1" ] && { printf '%s' "$1"; return 0; }
  return 1
}

remote_attach() {  # remote_attach <host> <sid> — never returns on success
  local host="$1" sid="$2" alias name
  if ! alias="$(ssh_alias "$host")"; then
    say "no SSH alias is known for '$host', and sj does not guess one. On $host, run:"
    echo "    sj attach ${sid:0:8}"
    say "(or name it: SCRUBJAY_SSH_HOSTS=\"$host=<ssh-alias>\" in ~/.config/scrubjay/config)"
    return 1
  fi
  # Which tmux session holds it is only known there: ask that host's own sj, non-interactively.
  # shellcheck disable=SC2016  # expands on the remote host
  name="$("$SSH_BIN" -o BatchMode=yes -o ConnectTimeout=8 "$alias" \
    'bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj.sh" where '"$sid" 2>/dev/null | head -n 1)"
  if [ -z "$name" ] || ! is_id "$name"; then
    say "found no tmux session holding ${sid:0:8} on $host: it may have ended since that snapshot, run"
    say "outside tmux there, or $host's scrubjay may predate sj. Look for yourself:"
    echo "    $SSH_BIN -t $alias    then    sj ls"
    return 1
  fi
  # That host's own sj attaches, with its own keeper. The name passed is_id, so it needs no quoting,
  # and no word starts with "=", which zsh (the login shell running it) would expand to a path.
  say "attaching over ssh: $SSH_BIN -t $alias sj attach $name"
  # shellcheck disable=SC2016  # expands on the remote host
  exec "$SSH_BIN" -t "$alias" 'bash "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hooks/../bin/sj.sh" attach '"$name"
}

# launch <cmd…> — run an agent the way the shell integration would: through sj-keep (so it lands in
# the keeper when SCRUBJAY_KEEP says so; sj-keep knows when this terminal already is one of its
# places), but without its "attach instead?" question, where sj already looked by id. Never returns.
launch() {
  if [ -t 0 ] && [ -t 1 ]; then
    exec bash "$APP/bin/sj-keep.sh" --as claude --force --no-offer -- "$@"
  fi
  exec "$@"
}

# local_here <sid> <rows> — this machine's live copies of <sid>, detached tmux first
local_here() {
  awk -F '\t' -v s="$1" '$1 == "here" && $3 == s && ($4 == "working" || $4 == "waiting" || $4 == "idle") {
    print (($6 == "-") ? 2 : ($7 == 1) ? 1 : 0) "\t" $0 }' <<<"$2" | sort -t "$TAB" -k1,1n | cut -f2-
}

# remote_live <sid> <rows> — the newest relayed live lease of <sid> on another host
remote_live() {
  awk -F '\t' -v s="$1" '$1 == "relay" && $3 == s && ($4 == "working" || $4 == "waiting" || $4 == "idle")' <<<"$2" |
    sort -t "$TAB" -k5,5nr | head -n 1
}

cmd_where() {
  local want="${1:-}" rows sid
  is_sid "$want" || { echo "usage: sj where <sid|sid8>" >&2; return 2; }
  rows="$(collect)"
  sid="$(pick "$want" "$rows")" || return 2
  [ -n "$sid" ] || return 1
  local_here "$sid" "$rows" | awk -F '\t' '$6 != "-" {print $6; exit}' | grep .
}

cmd_attach() {
  local want="${1:-}" rows sid hit host tmux att pid
  [ -n "$want" ] || { echo "usage: sj attach <tmux-name|sid|sid8>" >&2; return 2; }
  if sjk_has "$want"; then
    say "attaching to $(sj_keeper) session '$want'"; sjk_attach "$want"
  fi
  is_sid "$want" || { say "no $(sj_keeper) session '$want' here, and it is not a session id"; return 1; }
  rows="$(collect)"
  sid="$(pick "$want" "$rows")" || return 2
  [ -n "$sid" ] || { say "no session matches '$want' (sj ls shows what runs where)"; return 1; }
  hit="$(local_here "$sid" "$rows" | head -n 1)"
  if [ -n "$hit" ]; then
    IFS="$TAB" read -r _ _ _ _ _ tmux att _ pid <<<"$hit"
    if [ "$tmux" = - ]; then
      say "${sid:0:8} runs here outside tmux (pid $pid), in the terminal it was started from: nothing to attach to."
      return 1
    fi
    say "attaching to $(sj_keeper) session '$tmux'$([ "$att" = 1 ] && echo ', already attached elsewhere (tmux shares it)')"
    sjk_attach "$tmux"
  fi
  hit="$(remote_live "$sid" "$rows")"
  if [ -n "$hit" ]; then
    host="$(cut -f2 <<<"$hit")"
    say "${sid:0:8} was $(cut -f4 <<<"$hit") on '$host' as of $(stamp "$(cut -f5 <<<"$hit")")"
    remote_attach "$host" "$sid"; return 1
  fi
  hit="$(awk -F '\t' -v s="$sid" '$3 == s' <<<"$rows" | sort -t "$TAB" -k5,5nr | head -n 1)"
  if [ -n "$hit" ]; then
    say "${sid:0:8} is not running: $(cut -f4 <<<"$hit") on '$(cut -f2 <<<"$hit")' at $(stamp "$(cut -f5 <<<"$hit")")."
  else
    say "${sid:0:8} is not running anywhere sj can see."
  fi
  say "to continue it:  sj resume ${sid:0:8}"
  return 1
}

cmd_resume() {
  local force=0 want="" rows sid hit host t cwd proj ans state tmux att pid
  local -a rest=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      *) if [ -z "$want" ]; then want="$1"; else rest+=("$1"); fi ;;
    esac
    shift
  done
  is_sid "$want" || { echo "usage: sj resume [--force] <sid|sid8> [claude args…]" >&2; return 2; }
  rows="$(collect)"
  sid="$(pick "$want" "$rows")" || return 2

  if [ -n "$sid" ]; then
    # 1. running here
    hit="$(local_here "$sid" "$rows" | head -n 1)"
    if [ -n "$hit" ]; then
      IFS="$TAB" read -r _ _ _ state _ tmux att _ pid <<<"$hit"
      if [ "$force" = 0 ] && [ "$tmux" != - ]; then
        say "${sid:0:8} is still running here ($state), in $(sj_keeper) session '$tmux'$([ "$att" = 1 ] && echo ', attached elsewhere too')."
        say "attaching to it: a fresh resume would be a second copy, and the two would diverge."
        sjk_attach "$tmux"
      elif [ "$force" = 0 ]; then
        say "${sid:0:8} is still running here outside tmux (pid $pid), in the terminal it was started from."
        say "a second copy would diverge from it, so sj will not start one. Go back to that terminal, or"
        echo "    sj resume --force ${sid:0:8}"
        return 3
      fi
      say "--force: starting a second copy although pid $pid still runs it here. The two will diverge."
    fi
    # 2. running elsewhere (as far as the last relayed lease says)
    hit="$(remote_live "$sid" "$rows")"
    if [ -n "$hit" ]; then
      host="$(cut -f2 <<<"$hit")"
      say "${sid:0:8} was $(cut -f4 <<<"$hit") on '$host' as of $(stamp "$(cut -f5 <<<"$hit")") (a relayed snapshot)."
      if [ "$force" = 0 ]; then
        if [ "${SJ_ASSUME_TTY:-0}" = 1 ] || { [ -t 0 ] && [ -t 1 ]; }; then
          printf 'sj: [A]ttach there over ssh, [h]and it off to this machine (a second copy: the two diverge), [q]uit? ' >&2
          ans=q; read -r ans || ans=q
          case "$ans" in
            ''|a|A) remote_attach "$host" "$sid"; return 1 ;;
            h|H) say "handing it off here. The copy on '$host' keeps running and will not see these turns." ;;
            *) return 0 ;;
          esac
        else
          say "it may still be running there. Attach to it, or hand it off anyway (a second copy):"
          echo "    sj attach ${sid:0:8}"
          echo "    sj resume --force ${sid:0:8}"
          return 3
        fi
      else
        say "--force: handing it off anyway. The copy on '$host' will not see these turns."
      fi
    fi
    # 3. stopped, and its transcript is here
    proj="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
    t="$(sj_ls_by_mtime "$proj" "$sid.jsonl" 2 | head -n 1)"
    if [ -n "$t" ]; then
      cwd="$(sj_adapter_call claude sjh_session_cwd "$t" 2>/dev/null)"
      if [ -n "$cwd" ] && [ -d "$cwd" ]; then
        sj_has "$CLAUDE_BIN" || { say "'$CLAUDE_BIN' is not on PATH"; return 127; }
        say "${sid:0:8} is not running, and its transcript is here: resuming it in $(sj_pretty_path "$cwd")"
        say "  cd $(sj_pretty_path "$cwd") && claude --resume $sid"
        cd "$cwd" || return 1
        launch "$CLAUDE_BIN" --resume "$sid" "${rest[@]+"${rest[@]}"}"
      fi
      say "${sid:0:8}'s folder '${cwd:-?}' is not here any more: handing it over to claude resume"
    fi
  fi
  # 4. not here: the cross-machine hand-off, into the folder you are standing in
  say "${sid:-$want} is not on this machine: handing it off from the archive into $(sj_pretty_path "$PWD") (claude resume)"
  launch bash "$APP/bin/sj-claude-resume.sh" "${sid:-$want}" "${rest[@]+"${rest[@]}"}"
}

# ── sj offer: the login question ─────────────────────────────────────────────────────────────────────
# bin/sj-shell.sh runs this once per interactive SSH login outside tmux. A phone push (sj-notify.sh)
# names the session, but the phone cannot copy just the attach line: so the login itself asks. Offered:
# a session pushed within SCRUBJAY_LOGIN_OFFER_WINDOW seconds (1800), whose agent is still alive and
# waiting or idle (not working: then it does not need you), in a tmux session no client is attached
# to. Newest push first. SCRUBJAY_LOGIN_OFFER=off turns it off. Silent when there is nothing.
offer_rows() {  # TSV <push-ts> <sid> <state> <tmux session> <project>, newest first, one per sid
  local f b sid ts lease state pid cwd line session attached panes window="${SCRUBJAY_LOGIN_OFFER_WINDOW:-1800}"
  case "$window" in ''|*[!0-9]*) window=1800 ;; esac
  panes="$(sjk_places)"
  for f in "$RUN/notify/"*.push; do
    [ -f "$f" ] || continue
    b="$(basename "$f" .push)"; sid="${b%.*}"
    is_id "$sid" || continue
    ts="$(cat "$f" 2>/dev/null)"; case "$ts" in ''|*[!0-9]*) continue ;; esac
    [ $((NOW - ts)) -le "$window" ] || continue
    lease="$RUN/live/$sid.lease"; [ -f "$lease" ] || continue
    IFS="$TAB" read -r state pid cwd < <(jq -r '[.state // "", .pid // "", .cwd // ""] | @tsv' "$lease" 2>/dev/null)
    case "$state" in waiting|idle) ;; *) continue ;; esac
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then continue; fi
    line="$(sj_keeper_place_of "$pid" "$panes")" || continue
    IFS="$TAB" read -r _ _ session attached <<<"$line"
    [ "${attached:-0}" = 0 ] || continue
    printf '%s\t%s\t%s\t%s\t%s\n' "$ts" "$sid" "$state" "$session" "$(basename "${cwd:-?}")"
  done | sort -t "$TAB" -k1,1nr | awk -F '\t' '!seen[$2]++'
}

cmd_offer() {
  local rows n i ans what pick
  [ "${SCRUBJAY_LOGIN_OFFER:-on}" = on ] || return 0
  [ -z "${TMUX:-}" ] || return 0
  [ "${SJ_OFFER_ASSUME_TTY:-0}" = 1 ] || { [ -t 0 ] && [ -t 1 ]; } || return 0
  rows="$(offer_rows)"; [ -n "$rows" ] || return 0
  n="$(printf '%s\n' "$rows" | wc -l | tr -d ' ')"
  i=0
  while IFS="$TAB" read -r ts sid state session proj; do
    i=$((i + 1))
    case "$state" in waiting) what="is waiting for a permission" ;; *) what="finished its turn, your move" ;; esac
    if [ "$n" = 1 ]; then printf 'scrubjay: %s · %s %s (push %s)\n' "$proj" "${sid:0:8}" "$what" "$(stamp "$ts")" >&2
    else printf '  %d) %s · %s %s (push %s)\n' "$i" "$proj" "${sid:0:8}" "$what" "$(stamp "$ts")" >&2; fi
  done <<<"$rows"
  # Throw away what is already waiting on the terminal: at a login that is the terminal's own
  # answers to queries made by the shell's startup (Termius sends some), not the person's answer.
  if [ -t 0 ]; then sleep 0.2; while read -r -s -t 0.2 -n 256 _; do :; done 2>/dev/null; fi
  local tries=0 noise=0 q
  if [ "$n" = 1 ]; then q='attach? [Y/n] '; pick=1
  else q="scrubjay: attach which? [1-$n, Enter = 1, n = none] "; pick=""; fi
  while :; do
    printf '%s' "$q" >&2
    ans=""; read -r ans || return 0
    # A line no person types here (long, or with quotes, braces or control characters) is the
    # terminal talking — Termius sends its shell integration after the first prompt it sees.
    # Skip it without using up a try, let the rest of it arrive, and ask again.
    if [ "${#ans}" -gt 8 ] || case "$ans" in *[\{\}\"\'[:cntrl:]]*) true ;; *) false ;; esac; then
      noise=$((noise + 1)); [ "$noise" -lt 200 ] || return 0
      if [ -t 0 ]; then while read -r -s -t 0.3 -n 4096 _; do :; done 2>/dev/null; fi
      printf '\n' >&2; continue
    fi
    case "$ans" in
      ''|y|Y|yes) pick="${pick:-1}"; break ;;
      n|N|no) return 0 ;;
      *[!0-9]*) ;;
      *) if [ "$ans" -ge 1 ] && [ "$ans" -le "$n" ]; then pick="$ans"; break; fi ;;
    esac
    # Not an answer: ask again rather than give up silently (three times, then leave it).
    tries=$((tries + 1)); [ "$tries" -lt 3 ] || return 0
  done
  session="$(printf '%s\n' "$rows" | sed -n "${pick}p" | cut -f4)"
  [ -n "$session" ] && sjk_attach "$session"
}

# ── sj ctl: agents steering agents ───────────────────────────────────────────────────────────────────
# A thin policy over the keeper, addressed by session id, never by pane: what an agent may do to
# another on this machine. Only what the keeper can guard (sjk_send: at its prompt only, never --force), and
# never answering a permission prompt or changing an agent's mode: there is no command for that.
ctl_usage() {
  cat <<'EOF'
usage: sj ctl ls                                  this machine's live agents: id, state, where, folder
       sj ctl read <sid> [--lines N]              its screen (the last N lines of its history with --lines)
       sj ctl wait <sid> [--timeout S]            until it stops working (default 180 s); prints its state
       sj ctl send <sid> [--wait S] -- <text>     a prompt, only while it is idle (hc keeper); with
                                                  --wait, until the turn it started ends
       sj ctl reply <sid> [--wait S] [--since T]  until its turn ends (default 600 s), then that reply; with
                                                  --since, only a reply written from epoch T on. Exit 3:
                                                  it waits at a permission prompt; 4: still working
       sj ctl interrupt <sid>                     its stop key (hc keeper)
       sj ctl run [--cwd DIR] [--model M] [--settings FILE] [--permission-mode MODE] [--worktree]
                  [--wait S] [--keep] [--porcelain] -- <prompt>
                                                  a new kept Claude session starting on <prompt>: a task
                                                  agent, stopped (screen saved, published) once its turn
                                                  ended and it sat idle 30 min, or its starter is gone.
                                                  --worktree: in a new git worktree of DIR's repo, removed
                                                  with it when nothing in it is unsaved. --wait: until its
                                                  turn ends, then its last reply, and it is stopped.
                                                  --keep: no task, kept like any other agent.
                                                  --settings, --permission-mode: a settings profile, and
                                                  what happens to what neither it nor your settings allow (dontAsk: denied, not asked)
                                                  --porcelain: prints <kept-in> <sid> <folder>, tab-separated
       sj ctl claim <branch> [--cwd DIR] [--for SID]
                                                  before a push: 0 when the branch is free or this task's
                                                  own (and claims it for the task), 5 and who owns it
                                                  when another agent, task or pull request does
       sj ctl stop <sid>                          = sj stop: screen saved, published, stopped
Not offered, on purpose: answering a permission prompt, changing an agent's mode, sending to itself.
EOF
}

# ctl_await <place> <sid> <cwd> <seconds> <since-epoch> — until the agent's turn is over: it is not working
# and its transcript holds a reply written at or after <since> (0: any). Just started or just sent to, it may
# not be working yet, and a bare wait would return at once. Sets st (idle|waiting|…) and reply.
ctl_await() {
  local place="$1" sid="$2" cwd="$3" wait="$4" since="${5:-0}" end left t
  sj_load_adapter claude 2>/dev/null
  end=$(( $(date +%s) + wait ))
  while :; do
    left=$(( end - $(date +%s) )); [ "$left" -gt 0 ] || left=1
    sjk_wait "$place" "$left" >/dev/null 2>&1
    st="$(local_here "$sid" "$(collect)" | head -n 1 | cut -f4)"
    t="$(sjh_find_live_transcript "$cwd" "$sid" 2>/dev/null)"
    reply=""; [ -n "$t" ] && reply="$(jq -rs --argjson since "$since" '[.[] | select(.type == "assistant")
        | select(((.timestamp // "") | sub("\\.[0-9]+"; "") | fromdateiso8601? // 0) >= $since)
        | [.message.content[]? | select(.type == "text") | .text] | join("\n") | select(. != "")] | last // empty' "$t" 2>/dev/null)"
    [ "$st" = idle ] && [ -n "$reply" ] && return 0
    [ "$st" = waiting ] && return 0
    [ -z "$st" ] && [ $(( $(date +%s) + wait - end )) -gt 30 ] && { st=gone; return 0; }   # not yet listed, at first
    [ "$(date +%s)" -lt "$end" ] || return 0
    sleep "${SJ_CTL_POLL:-3}"
  done
}

# ctl_target <want> — "<sid>\t<place>\t<state>" of a live agent here, or a message and 1
ctl_target() {
  local want="$1" rows sid hit host
  is_sid "$want" || { say "'$want' is not a session id (sj ctl ls lists them)"; return 2; }
  rows="$(collect)"
  sid="$(pick "$want" "$rows")" || return 2
  [ -n "$sid" ] || { say "no session matches '$want' (sj ctl ls)"; return 1; }
  hit="$(local_here "$sid" "$rows" | head -n 1)"
  if [ -z "$hit" ]; then
    hit="$(remote_live "$sid" "$rows")"
    if [ -n "$hit" ]; then host="$(cut -f2 <<<"$hit")"; say "${sid:0:8} runs on $host: sj ctl acts on this machine's agents; there: ssh $host sj ctl …"
    else say "${sid:0:8} is not running"; fi
    return 1
  fi
  if [ "$(cut -f6 <<<"$hit")" = - ]; then
    say "${sid:0:8} runs outside any kept session (pid $(cut -f9 <<<"$hit")): nothing sj can reach"; return 1
  fi
  printf '%s\t%s\t%s\n' "$sid" "$(cut -f6 <<<"$hit")" "$(cut -f4 <<<"$hit")"
}

ctl_self() {  # ctl_self <sid> — 0 when it is the agent running this
  local me="${CLAUDE_CODE_SESSION_ID:-${SCRUBJAY_SESSION_ID:-}}"
  [ -n "$me" ] && [ "$me" = "$1" ]
}

cmd_ctl() {
  local sub="${1:-}" t sid place state lines=0 timeout=180 wait="" cwd="$PWD" rc start
  [ $# -gt 0 ] && shift
  case "$sub" in
    ls)
      collect | awk -F '\t' -v OFS='\t' '$1 == "here" && ($4 == "working" || $4 == "waiting" || $4 == "idle") {
        print substr($3, 1, 8), $4, ($6 == "-" ? "(not kept)" : $6) ($7 == 1 ? " *" : ""), $8 }' |
        { printf 'SESSION\tSTATE\tKEPT IN (* attached)\tFOLDER\n'; cat; } | column -t -s "$TAB" 2>/dev/null || cat
      return 0 ;;
    read)
      t="$(ctl_target "${1:-}")" || return $?; shift
      [ "${1:-}" = --lines ] && { lines="${2:-0}"; case "$lines" in ''|*[!0-9]*) say "--lines takes a number"; return 2 ;; esac; }
      IFS="$TAB" read -r sid place state <<<"$t"
      if [ "$lines" -gt 0 ]; then sjk_capture "$place" all | tail -n "$lines"; else sjk_capture "$place"; fi ;;
    wait)
      t="$(ctl_target "${1:-}")" || return $?; shift
      [ "${1:-}" = --timeout ] && { timeout="${2:-}"; case "$timeout" in ''|*[!0-9]*) say "--timeout takes seconds"; return 2 ;; esac; }
      IFS="$TAB" read -r sid place state <<<"$t"
      sjk_wait "$place" "$timeout"; rc=$?
      [ "$rc" = 3 ] || return "$rc"
      # A keeper without its own wait: the session's state, as sj reads it, until it is not working
      start="$(date +%s)"
      while [ "$state" = working ] && [ $(( $(date +%s) - start )) -lt "$timeout" ]; do
        sleep "${SJ_CTL_POLL:-3}"
        state="$(local_here "$sid" "$(collect)" | head -n 1 | cut -f4)"; [ -n "$state" ] || state=gone
      done
      printf '{"sid": "%s", "state": "%s"}\n' "$sid" "$state"
      [ "$state" != working ] ;;
    send)
      t="$(ctl_target "${1:-}")" || return $?; shift
      while [ $# -gt 0 ]; do
        case "$1" in
          --wait) wait="${2:-}"; case "$wait" in ''|*[!0-9]*) say "--wait takes seconds"; return 2 ;; esac; shift 2 ;;
          --) shift; break ;;
          *) break ;;
        esac
      done
      [ -n "${*}" ] || { say "nothing to send: sj ctl send <sid> -- <text>"; return 2; }
      IFS="$TAB" read -r sid place state <<<"$t"
      ctl_self "$sid" && { say "that is this agent: a session does not send to itself"; return 2; }
      sjk_send "$place" "$*" ${wait:+"$wait"}; rc=$?
      # a task agent counts its starter's prompts: a turn beyond them is a human's (bin/sj-reap.sh)
      [ "$rc" = 0 ] && sj_task_get "$place" sent >/dev/null && sj_task_set "$place" sent "$(( $(sj_task_get "$place" sent) + 1 ))"
      [ "$rc" = 9 ] && say "${sid:0:8} is $state, not idle at its prompt: not sent (sj ctl wait ${sid:0:8}, then again)"
      return "$rc" ;;
    reply)
      # The reply that ends its current turn: printed, exit 0. 3: it waits at a permission prompt (a
      # human's); 4: still working after --wait; 1: gone. --since: only a reply written from then on.
      # An agent started a moment ago may not be listed, or not as kept, yet: give it a minute.
      local tries=0
      until t="$(ctl_target "${1:-}" 2>/dev/null)"; do
        tries=$((tries + 1)); [ "$tries" -lt "${SJ_CTL_GRACE:-30}" ] || { t="$(ctl_target "${1:-}")" || return $?; }
        sleep 2
      done
      shift
      local since=0; wait=600
      while [ $# -gt 0 ]; do
        case "$1" in
          --wait)  wait="${2:-}";  case "$wait"  in ''|*[!0-9]*) say "--wait takes seconds"; return 2 ;; esac; shift 2 ;;
          --since) since="${2:-}"; case "$since" in ''|*[!0-9]*) say "--since takes epoch seconds"; return 2 ;; esac; shift 2 ;;
          *) say "sj ctl reply: unknown argument '$1'"; return 2 ;;
        esac
      done
      IFS="$TAB" read -r sid place state <<<"$t"
      cwd="$(local_here "$sid" "$(collect)" | head -n 1 | cut -f8)"
      ctl_await "$place" "$sid" "$cwd" "$wait" "$since"
      case "$st" in
        idle)    printf '%s\n' "$reply"; return 0 ;;
        waiting) say "${sid:0:8} waits at a permission prompt: that is for a human (sj attach ${sid:0:8})"; return 3 ;;
        gone)    say "${sid:0:8} is gone"; return 1 ;;
        *)       say "${sid:0:8} is still ${st:-starting} after ${wait}s"; return 4 ;;
      esac ;;
    interrupt)
      t="$(ctl_target "${1:-}")" || return $?
      IFS="$TAB" read -r sid place state <<<"$t"
      ctl_self "$sid" && { say "that is this agent"; return 2; }
      sjk_interrupt "$place" ;;
    run) ctl_run "$@" ;;
    claim) ctl_claim "$@" ;;
    stop) cmd_stop "$@" ;;
    help|-h|--help) ctl_usage ;;
    *) ctl_usage >&2; return 2 ;;
  esac
}

# ctl_run [--cwd DIR] [--model M] [--settings FILE] [--permission-mode MODE] [--worktree] [--wait S] [--keep] -- <prompt> — start a kept Claude session. A
# task agent unless --keep: <run>/tasks/<group> (sj_task_file in bin/lib.sh) says who started it and
# what it owns, and bin/sj-reap.sh stops it once done. Started from inside hc, it is the caller's child.
ctl_run() {
  local cwd="$PWD" model="" settings="" pmode="" wt=0 wait="" keep=0 porcelain=0 name repo base branch dir sid="" t i st reply
  while [ $# -gt 0 ]; do
    case "$1" in
      --cwd) cwd="${2:-}"; shift 2 ;;
      --model) model="${2:-}"; [ -n "$model" ] || { say "--model takes a model name"; return 2; }; shift 2 ;;
      --settings) settings="${2:-}"; [ -f "$settings" ] || { say "--settings: no file '$settings'"; return 2; }; shift 2 ;;
      --permission-mode) pmode="${2:-}"
        case "$pmode" in dontAsk|acceptEdits|plan|manual) ;;
          *) say "--permission-mode: dontAsk, acceptEdits, plan or manual (never bypassPermissions or auto)"; return 2 ;; esac
        shift 2 ;;
      --worktree) wt=1; shift ;;
      --wait) wait="${2:-}"; case "$wait" in ''|*[!0-9]*) say "--wait takes seconds"; return 2 ;; esac; shift 2 ;;
      --keep) keep=1; shift ;;
      --porcelain) porcelain=1; shift ;;
      --) shift; break ;;
      -*) say "sj ctl run: unknown flag '$1' (the prompt goes after --)"; ctl_usage >&2; return 2 ;;
      *) break ;;
    esac
  done
  [ -n "${*}" ] || { say "nothing to run: sj ctl run [--cwd DIR] [--model M] [--worktree] [--wait S] [--keep] -- <prompt>"; return 2; }
  [ -d "$cwd" ] || { say "no folder $cwd"; return 1; }
  [ "$wt" = 1 ] && [ "$keep" = 1 ] && { say "--worktree belongs to a task: not with --keep"; return 2; }
  if [ "$wt" = 1 ]; then
    repo="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || { say "--worktree: $cwd is not in a git repository"; return 1; }
    sj_timeout 30 git -C "$repo" fetch -q origin 2>/dev/null
    base="$(git -C "$repo" rev-parse -q --verify origin/HEAD 2>/dev/null || git -C "$repo" rev-parse -q --verify origin/main 2>/dev/null || git -C "$repo" rev-parse HEAD)"
    i="$(date +%Y%m%d-%H%M%S)"
    branch="sj/task-$i"; dir="$(dirname "$repo")/$(basename "$repo")-task-$i"
    git -C "$repo" worktree add -q -b "$branch" "$dir" "$base" 2>/dev/null || { say "--worktree: git could not add $dir"; return 1; }
    cwd="$dir"
  fi
  local parent=() idarg=() modelarg=()
  [ -n "$model" ] && modelarg=(--model "$model")
  [ -n "$settings" ] && modelarg+=(--settings "$(cd "$(dirname "$settings")" && pwd)/$(basename "$settings")")
  [ -n "$pmode" ] && modelarg+=(--permission-mode "$pmode")
  [ "$keep" = 0 ] && [ -n "${HC_TERMINAL_ID:-}" ] && [ "$(sj_keeper)" = hc ] && parent=(--parent "$HC_TERMINAL_ID")
  # A task gets its session id up front: the catalogue marks that session, and only it, as a task
  # (sj_log_row: task=<starter>), and --wait needs no lookup. The env reaches the agent through
  # sj-keep's environment file; a task the task starts sets its own.
  sid=""
  if [ "$keep" = 0 ] && sid="$(python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null)" && [ -n "$sid" ]; then
    idarg=(--session-id "$sid")
    export SCRUBJAY_TASK_SESSION="$sid" SCRUBJAY_TASK_PARENT="${CLAUDE_CODE_SESSION_ID:-${SCRUBJAY_SESSION_ID:-person}}"
  fi
  name="$(cd "$cwd" && bash "$APP/bin/sj-keep.sh" --detach "${parent[@]+"${parent[@]}"}" --as claude -- "$CLAUDE_BIN" "${idarg[@]+"${idarg[@]}"}" "${modelarg[@]+"${modelarg[@]}"}" "$*" | tail -n 1)" || name=""
  if [ -z "$name" ]; then
    say "could not start a kept session in $cwd"
    [ "$wt" = 1 ] && git -C "$repo" worktree remove "$dir" 2>/dev/null && git -C "$repo" branch -q -D "$branch" 2>/dev/null
    return 1
  fi
  if [ "$keep" = 0 ]; then
    rm -f "$(sj_task_file "$name")"
    sj_task_set "$name" started "$(date +%s)"
    sj_task_set "$name" parent "${CLAUDE_CODE_SESSION_ID:-${SCRUBJAY_SESSION_ID:-}}"
    sj_task_set "$name" sent 0
    [ -n "$sid" ] && sj_task_set "$name" sid "$sid"
    if [ "$wt" = 1 ]; then
      sj_task_set "$name" worktree "$dir"; sj_task_set "$name" repo "$repo"
      sj_task_set "$name" base "$base"; sj_task_set "$name" branch "$branch"
    fi
  fi
  if [ "$porcelain" = 1 ]; then printf '%s\t%s\t%s\n' "$name" "$sid" "$cwd"
  else echo "started $name in $(sj_pretty_path "$cwd")${parent[*]:+, under this terminal in Herdr}$([ "$keep" = 0 ] && printf ', a task agent')${sid:+, session ${sid:0:8}}"; fi
  [ -n "$wait" ] || return 0
  # --wait: its id (known when python3 gave one), then its turn, then its last reply, then it is stopped
  [ -n "$sid" ] || for _ in $(seq 1 60); do
    sid="$(collect | awk -F '\t' -v n="$name" '$1 == "here" && $6 == n {print $3; exit}')"
    [ -n "$sid" ] && break; sleep 1
  done
  [ -n "$sid" ] || { say "$name: no session id after 60 s; look with: sj ctl ls"; return 1; }
  ctl_await "$name" "$sid" "$cwd" "$wait" 0
  case "$st" in
    idle) ;;
    waiting) say "${sid:0:8} waits at a permission prompt: that is for a human (sj attach ${sid:0:8})"; return 1 ;;
    *) say "${sid:0:8} is still ${st:-starting} after ${wait}s: left running (sj ctl wait ${sid:0:8})"; return 1 ;;
  esac
  printf '%s\n' "${reply:-(no reply text in its transcript)}"
  [ "$keep" = 1 ] && return 0
  SJ_KEEP_TMUX="$TMUX_BIN" bash "$APP/bin/sj-reap.sh" stop "$sid" "task done (sj ctl run --wait)"
}

# repo_id <dir> — one repository however many clones: its origin's URL, else its git directory
repo_id() {
  git -C "$1" remote get-url origin 2>/dev/null ||
    (cd "$1" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)
}

# ctl_claim <branch> [--cwd DIR] [--for SID] — may this agent (or task SID) push to <branch>? Exit 0 and
# the claim recorded in its task record, or 5 and who owns it. Owned: another live agent's checkout of
# the same repository (any clone) is on it; another live task claimed it; or it is on origin or has an
# open pull request and is not this task's (its worktree branch, or one it claimed while the branch was
# new). A check that cannot be made counts as owned.
ctl_claim() {
  local br="" cwd="$PWD" me="${CLAUDE_CODE_SESSION_ID:-${SCRUBJAY_SESSION_ID:-${SCRUBJAY_TASK_SESSION:-}}}"
  local repo cd mine=0 group="" f s owners="" src sid state c prs NL=$'\n'
  while [ $# -gt 0 ]; do
    case "$1" in
      --cwd) cwd="${2:-}"; shift 2 ;;
      --for) me="${2:-}"; shift 2 ;;
      -*) say "sj ctl claim: unknown flag '$1'"; return 2 ;;
      *) [ -z "$br" ] || { say "sj ctl claim: one branch"; return 2; }; br="$1"; shift ;;
    esac
  done
  [ -n "$br" ] || { say "usage: sj ctl claim <branch> [--cwd DIR] [--for SID]"; return 2; }
  git check-ref-format --branch "$br" >/dev/null 2>&1 || { say "'$br' is not a branch name"; return 2; }
  repo="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || { say "$cwd is not in a git repository"; return 1; }
  cd="$(repo_id "$repo")" || return 1
  # this agent's task record, and whether the branch is already its own
  if [ -n "$me" ]; then
    for f in "$(sj_progress_dir)"/tasks/*; do
      [ -f "$f" ] && grep -qx "sid=$me" "$f" && { group="$(basename "$f")"; break; }
    done
  fi
  if [ -n "$group" ]; then
    { [ "$(sj_task_get "$group" branch)" = "$br" ] || grep -qxF "claim=$cd|$br" "$(sj_task_file "$group")"; } && mine=1
  fi
  # another live agent on it, here: its checkout, or its task's claim
  while IFS="$TAB" read -r src _ sid state _ _ _ c _; do
    [ "$src" = here ] && live_state "$state" && [ "$sid" != "$me" ] || continue
    if [ "$c" != - ] && [ -d "$c" ] && [ "$(git -C "$c" branch --show-current 2>/dev/null)" = "$br" ]; then
      [ "$(repo_id "$c")" = "$cd" ] && { owners="$owners
agent ${sid:0:8} ($state) has it checked out in $(sj_pretty_path "$c")"; continue; }
    fi
    for f in "$(sj_progress_dir)"/tasks/*; do
      [ -f "$f" ] && grep -qx "sid=$sid" "$f" && grep -qxF "claim=$cd|$br" "$f" &&
        { owners="$owners
task agent ${sid:0:8} ($state) claimed it"; break; }
    done
  done < <(collect)
  if [ "$mine" = 0 ]; then
    s="$(sj_timeout 30 git -C "$repo" ls-remote --heads origin "refs/heads/$br" 2>/dev/null)" ||
      owners="$owners
could not ask origin whether it exists"
    [ -n "$s" ] && owners="$owners
it is on origin, and this agent did not create it"
    if prs="$(cd "$repo" && sj_timeout 30 "${SJ_CTL_GH:-gh}" pr list --head "$br" --state open --json number,url,author \
        -q '.[] | "open pull request #\(.number) by \(.author.login): \(.url)"' 2>/dev/null)"; then
      [ -n "$prs" ] && owners="$owners
$prs"
    else
      owners="$owners
could not list its open pull requests (gh)"
    fi
  fi
  if [ -n "$owners" ]; then
    say "$br is not yours to push to:"; sed 's/^/  /' <<<"${owners#"$NL"}" >&2
    return 5
  fi
  [ -n "$group" ] && [ "$mine" = 0 ] && sj_task_set "$group" claim "$cd|$br"
  echo "$br: free to push${group:+, claimed for ${me:0:8}}"
}

cmd_stop() {
  local t sid
  t="$(ctl_target "${1:-}")" || return $?
  sid="$(cut -f1 <<<"$t")"
  ctl_self "$sid" && { say "that is this agent: it ends with /exit, not sj stop"; return 2; }
  SJ_KEEP_TMUX="$TMUX_BIN" bash "$APP/bin/sj-reap.sh" stop "$sid" "stopped with sj stop"
}

usage() { awk 'NR > 4 && /^#/ {sub(/^# ?/, ""); print; next} NR > 4 {exit}' "${BASH_SOURCE[0]}"; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  pick|p)   cmd_pick "$@" ;;
  ls|list)  cmd_ls ;;
  rows)     cmd_rows ;;
  view|v)   cmd_view "$@" ;;
  attach|a) cmd_attach "$@" ;;
  resume|r) cmd_resume "$@" ;;
  where)    cmd_where "$@" ;;
  offer)    cmd_offer ;;
  job|jobs) exec bash "$APP/bin/sj-job.sh" "$@" ;;
  shots)    exec bash "$APP/bin/sj-shots.sh" "$@" ;;
  link)     sj_load_config; SCRUBJAY_VIEW_NEXTCLOUD="${SCRUBJAY_VIEW_NEXTCLOUD:-}" SCRUBJAY_VIEW_NEXTCLOUD_MAP="${SCRUBJAY_VIEW_NEXTCLOUD_MAP:-}" exec python3 "$APP/bin/sj-cloudlink.py" "$@" ;;
  ctl)      cmd_ctl "$@" ;;
  stop)     cmd_stop "$@" ;;
  help|-h|--help) usage ;;
  '') if [ -t 0 ] && [ -t 1 ]; then cmd_pick; fi; usage; exit 2 ;;
  -*) cmd_pick "$cmd" "$@" ;;
  *) echo "sj: unknown command '$cmd' (pick, ls, attach, resume, view, where, job, shots, link, ctl, stop, help)" >&2; exit 2 ;;
esac
