#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# sj job: agents that start on their own, on a schedule. A job is a spec in <data>/jobs/<name>.toml
# (docs/jobs.md); every run is an ordinary archived session, so /sjview shows what each one did.
#
#   usage: sj job list                         every job, the host that runs it, when
#          sj job show <name>                  the spec as read, and the command a run would start
#          sj job run <name> [--trigger manual|schedule] [--dry-run] [--detach] [--args <text> | -- <args>]
#                                              one run now, on this host (the job's own host only);
#                                              --detach: in the background, outliving the caller;
#                                              <args> fill {{args}} in its prompts
#          sj job skills <dir>                 a /flow-<name> skill per workflow here (claude-sync)
#          sj job flows                        this host's workflows with their args and description
#          sj job status [<name>]              the last run of each job here, and the next one
#          sj job log <name> [<run-id>]        a run's record (the latest by default)
#          sj job install [--dry-run]          systemd user timers for this host's jobs; prunes ours
#                                              for jobs that are gone, disabled or moved elsewhere
#          sj job remove <name> [--dry-run]    this job's timer, off and gone
#          sj job enable|disable <name>        start or stop its timer (the spec stays)
#          sj job edit show|save|profile-save|perm …   the workflow editor's engine (bin/sj-flowedit.py)
#
# A run: refuse unless the spec's host is this one; take the job's lock (a run still going makes
# this one a "skipped: overlap" record); run `pre` in the job's folder; then
#   claude -p --session-id <uuid> --model … --effort … --settings <profile>
#          --permission-mode dontAsk --output-format stream-json --verbose "<prompt>"
# under a timeout, then each [[turns]] prompt with --resume <uuid>. dontAsk is the point: whatever
# the profile does not allow is denied, never asked, whatever default mode the user's settings set.
# The agent gets SCRUBJAY_JOB / SCRUBJAY_RUN / SCRUBJAY_TRIGGER, which the catalogue row of its own
# session (SCRUBJAY_JOB_SESSION) carries, and SCRUBJAY_JOB_DIR, a scratch folder for this run. Push and the bell are off: the job notifies.
#
# The record, <run>/jobs/<job>/<run-id>.run, says what happened: start, end, status (ok, failed,
# timeout, skipped), exit codes, sessions, the last reply, usage, and every tool call the profile
# denied, so a gap in the allow-list shows. It and the raw stream travel like transcripts, to
# <archive>/<host>/jobs/<job>/. `notify` gets the record on stdin after every run; a spec without one
# gets <data>/jobs/notify.sh if that exists, else a phone push for failures and for results with a
# URL (bin/sj-notify.sh job). `notify = "off"`: nothing.
#
# `on_failure`, if the spec has one, is a prompt for a fresh session after a failed or timed-out run
# (the run's own session may be dead). It still holds the lock, sees SCRUBJAY_FAILED_RECORD and
# SCRUBJAY_FAILED_STREAM, and has its own timeout; the record gains an `on_failure` field before notify.
set -uo pipefail

APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"
sj_load_config

CLAUDE_BIN="${SJ_JOB_CLAUDE:-claude}"          # tests point these at stubs
SYSTEMCTL="${SJ_JOB_SYSTEMCTL:-systemctl}"
UNIT_DIR="${SJ_JOB_UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
NOTIFY_TIMEOUT=120
ONFAIL_TIMEOUT="${SJ_JOB_ONFAIL_TIMEOUT:-1800}"   # an on_failure session: a report, not the job again

say() { printf 'sj job: %s\n' "$*" >&2; }
die() { say "$*"; exit "${2:-1}"; }
usage() { awk 'NR > 4 && /^#/ {sub(/^# ?/, ""); print; next} NR > 4 {exit}' "${BASH_SOURCE[0]}"; }
jf() { printf '%s' "$1" | jq -r "$2"; }       # jf <json> <filter>
q() { printf '%q' "$1"; }

job_names() {
  local d f; d="$(sj_jobs_dir)" || return 0
  for f in "$d"/*.toml; do [ -f "$f" ] && basename "$f" .toml; done
}

unit_name() { printf 'scrubjay-job-%s' "$1"; }

# The claude command for the first prompt (resume="") or a turn (resume=<sid>), one word per line.
claude_argv() {  # claude_argv <spec> <sid> <prompt> [resume]
  local s="$1" sid="$2" prompt="$3" resume="${4:-}" v
  printf '%s\n' "$CLAUDE_BIN" -p
  if [ -n "$resume" ]; then printf '%s\n' --resume "$sid"; else printf '%s\n' --session-id "$sid"; fi
  v="$(jf "$s" .model)";   [ -n "$v" ] && printf '%s\n' --model "$v"
  v="$(jf "$s" .effort)";  [ -n "$v" ] && printf '%s\n' --effort "$v"
  v="$(jf "$s" .profile)"; [ -n "$v" ] && printf '%s\n' --settings "$v"
  printf '%s\n' --permission-mode "$(jf "$s" .permission_mode)" --output-format stream-json --verbose
  printf '%s' "$prompt" | tr '\n' ' '; echo
}

new_uuid() {
  python3 -c 'import uuid; print(uuid.uuid4())'
}

# ---- the lock: mkdir is atomic everywhere; a holder that died does not block the job for good ----
lock_take() {  # lock_take <dir>
  mkdir "$1" 2>/dev/null && { echo $$ > "$1/pid"; return 0; }
  local pid; pid="$(cat "$1/pid" 2>/dev/null)"
  if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
    rm -rf "$1"; mkdir "$1" 2>/dev/null && { echo $$ > "$1/pid"; return 0; }
  fi
  return 1
}

# ---- relay a record next to the transcripts (same backend as hooks/ship-transcript.sh) ----
ship() {  # ship <file> <relpath>
  [ "${SCRUBJAY_NOSHIP:-0}" = 1 ] && return 0
  local impl="$APP/hooks/transports/${SCRUBJAY_TRANSCRIPT_BACKEND:-git}.sh"
  [ -f "$impl" ] || return 0
  ( # shellcheck source=/dev/null
    . "$impl" && transport_ship "$1" "$2" ) >/dev/null 2>&1
}

# ---- the job log: one line per run in <runs>/jobs.log, each run's own output in <rid>.log ----
# Both ride beside the records, to <archive>/<host>/jobs/. Runs older than SCRUBJAY_JOB_KEEP_DAYS
# (30; 0 = keep all) leave both places: here at every run, and in the archive where it is a
# directory on this machine (the local backend). A receiver over the network keeps what it was sent.
KEEP_DAYS="${SCRUBJAY_JOB_KEEP_DAYS:-30}"
joblog_write() {  # joblog_write <record> <work> <run-log>
  local f
  { jq -r '"# \(.job) · \(.run) · \(.status) · \(.trigger) · \(.start) → \(.end)"' "$1" 2>/dev/null
    for f in pre.log stderr.log on_failure.stderr.log; do
      [ -s "$2/$f" ] && { printf '\n== %s\n' "$f"; tail -c 200000 "$2/$f"; }
    done; } > "$3"
  jq -r 'def secs: (sub("Z$"; "") + "Z") | fromdateiso8601? // 0;
    [(.end | secs | localtime | strftime("%Y-%m-%d %H:%M")), .job, .run, .status,
     (((.end | secs) - (.start | secs)) | "\(. / 60 | floor)m\(. % 60)s"), .reason, "session " + .session[:8]]
    | map(select(. != null and . != "")) | join(" · ")' "$1" >> "$(sj_runs_dir)/jobs.log" 2>/dev/null
}
joblog_prune() {  # joblog_prune <job> — runs and log lines older than KEEP_DAYS
  [ "$KEEP_DAYS" -gt 0 ] 2>/dev/null || return 0
  local cut cutd d e b log
  cut="$(python3 -c 'import sys, time; print(time.strftime("%Y%m%d", time.localtime(time.time() - 86400 * int(sys.argv[1]))))' "$KEEP_DAYS" 2>/dev/null)" || return 0
  cutd="${cut:0:4}-${cut:4:2}-${cut:6:2}"
  for d in "$(sj_runs_dir)/$1" \
           "${SCRUBJAY_LOCAL_CHATS:+$( [ "${SCRUBJAY_TRANSCRIPT_BACKEND:-git}" = local ] && printf '%s/%s/jobs/%s' "$SCRUBJAY_LOCAL_CHATS" "$here" "$1")}"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for e in "$d"/[0-9]*; do
      [ -e "$e" ] || continue; b="${e##*/}"
      case "${b:0:8}" in *[!0-9]*) continue ;; esac   # a run's files start with its date
      [ "${b:0:8}" -lt "$cut" ] && rm -rf -- "$e"
    done
  done
  log="$(sj_runs_dir)/jobs.log"
  [ -f "$log" ] && awk -v c="$cutd" 'substr($0, 1, 10) >= c' "$log" > "$log.$$" && mv -f "$log.$$" "$log"
  return 0
}

# ---- on_failure: a fresh session, told where the failed run's evidence is; its outcome joins the record
run_on_failure() {  # run_on_failure <spec> <record> <work> <cwd> <out-stream> <failed-stream> <env…>
  local s="$1" rec="$2" work="$3" cwd="$4" out="$5" failed="$6"; shift 6
  local fsid rc w a=() envs=("$@")
  fsid="$(new_uuid)" || return 0
  mkdir -p "$work"
  while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" "$fsid" "$(jf "$s" .on_failure)")
  ( cd "$cwd" 2>/dev/null || cd "$HOME" || exit
    export "${envs[@]}" SCRUBJAY_JOB_SESSION="$fsid" SCRUBJAY_FAILED_RECORD="$rec" SCRUBJAY_FAILED_STREAM="$failed"
    sj_timeout "$ONFAIL_TIMEOUT" "${a[@]}" ) > "$out" 2>> "$work/on_failure.stderr.log" </dev/null
  rc=$?
  local result; result="$(jq -rs 'map(select(.type? == "result")) | last | .result // ""' "$out" 2>/dev/null)"
  jq --arg sid "$fsid" --argjson rc "$rc" --arg result "$result" \
    '.on_failure = {session: $sid, exit_code: $rc, result: $result,
       status: (if $rc == 0 then "ok" elif ($rc == 124 or $rc == 137) then "timeout" else "failed" end)}' \
    "$rec" > "$rec.tmp" && mv -f "$rec.tmp" "$rec"
  rm -f "$rec.tmp"
}

# The command that gets the record: the spec's notify; "off" for none; else <data>/jobs/notify.sh, the
# user's default for every job; else the push (bin/sj-notify.sh job).
notify_cmd() {  # notify_cmd <spec>
  local v d; v="$(jf "$1" .notify)"
  case "$v" in off) return 0 ;; ?*) printf '%s' "$v"; return 0 ;; esac
  d="$(sj_jobs_dir 2>/dev/null)"
  if [ -n "$d" ] && [ -f "$d/notify.sh" ]; then printf 'bash %q' "$d/notify.sh"
  else printf 'bash %q job' "$APP/bin/sj-notify.sh"; fi
}

cmd_list() {
  local n s here; here="$(sj_host)"
  printf '%-28s %-10s %-8s %s\n' JOB HOST STATE WHEN
  for n in $(job_names); do
    if ! s="$(sj_job_get "$n" 2>/dev/null)"; then printf '%-28s %-10s %-8s %s\n' "$n" "?" invalid "(sj job show $n)"; continue; fi
    local st=off
    if [ "$(jf "$s" .enabled)" != true ]; then st=disabled
    elif [ "$(jf "$s" .host)" != "$here" ]; then st=elsewhere
    elif [ -f "$UNIT_DIR/$(unit_name "$n").timer" ]; then st=timer; fi
    printf '%-28s %-10s %-8s %s\n' "$n" "$(jf "$s" .host)" "$st" "$(jf "$s" .when)"
  done
}

cmd_show() {
  local n="${1:?usage: sj job show <name>}" s; s="$(sj_job_get "$n")" || exit $?
  if [ "$(jf "$s" '.steps | length')" -gt 0 ]; then   # a workflow: its agents first, as the editor shows them
    printf '%s' "$s" | python3 "$APP/bin/sj-flowedit.py" strip; echo
  fi
  printf '%s\n' "$s" | jq .
  echo; echo "# a run starts:"
  local a=(); while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" '<session-uuid>' "$(jf "$s" .prompt)")
  printf '  (cd %s && ' "$(q "$(jf "$s" .cwd)")"; printf '%q ' "${a[@]}"; echo ')'
}

# ---- run ----------------------------------------------------------------------------------------
cmd_run() {
  local n="" trigger=manual dry=0 detach=0 args=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --trigger) trigger="${2:?}"; shift 2 ;;
      --args)    args="${2-}"; shift 2 ;;
      --)        shift; args="$*"; break ;;   # the rest is the run's arguments ({{args}})
      --dry-run) dry=1; shift ;;
      --detach)  detach=1; shift ;;
      -*) die "unknown option '$1'" 2 ;;
      *) n="$1"; shift ;;
    esac
  done
  [ -n "$n" ] || die "usage: sj job run <name> [--trigger manual|schedule] [--dry-run] [--detach] [--args <text> | -- <args>]" 2
  case "$trigger" in manual|schedule) ;; *) die "trigger is manual or schedule" 2 ;; esac
  local s; s="$(sj_job_get "$n" "$args")" || exit $?
  local here host cwd tsec; here="$(sj_host)"; host="$(jf "$s" .host)"; cwd="$(jf "$s" .cwd)"; tsec="$(jf "$s" .timeout_s)"
  [ "$host" = "$here" ] || die "'$n' runs on $host, not here ($here)" 3
  [ "$(jf "$s" .harness)" = claude ] || die "only claude jobs run for now" 2

  # From a session (/sjjob run): the run outlives it, in its own session, with none of its env.
  if [ "$detach" = 1 ] && [ "$dry" = 0 ]; then
    local log; log="$(sj_runs_dir)/$n/detached.log"; mkdir -p "${log%/*}"
    if sj_has setsid; then setsid bash "${BASH_SOURCE[0]}" run "$n" --trigger "$trigger" --args "$args" >> "$log" 2>&1 </dev/null &
    else nohup bash "${BASH_SOURCE[0]}" run "$n" --trigger "$trigger" --args "$args" >> "$log" 2>&1 </dev/null & fi
    say "started $n in the background (pid $!); how it goes: sj job status $n, sj job log $n"
    return 0
  fi
  # The agent is its own session, not a child of whichever one started it.
  unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID SCRUBJAY_SESSION_ID

  local rid sid dir work rec stream
  rid="$(date +%Y%m%d-%H%M%S)-$(printf '%04x' $((RANDOM)))"
  sid="$(new_uuid)" || die "python3 is needed for a session id"
  dir="$(sj_runs_dir)/$n"; work="$dir/$rid"; rec="$dir/$rid.run"; stream="$dir/$rid.stream"
  local -a pre=() turns=()
  # NUL-separated: one pre entry is one command, even when it spans lines.
  while IFS= read -r -d '' w; do pre+=("$w"); done < <(printf '%s' "$s" | jq -j '.pre[] + "\u0000"')
  while IFS= read -r w; do turns+=("$w"); done < <(jf "$s" '.turns[] | gsub("\n"; " ")')
  local -a env=(SCRUBJAY_JOB="$n" SCRUBJAY_RUN="$rid" SCRUBJAY_TRIGGER="$trigger" SCRUBJAY_JOB_DIR="$work"
                SCRUBJAY_JOB_SESSION="$sid"
                SCRUBJAY_PUSH=off SCRUBJAY_NOTIFY=off)

  if [ "$dry" = 1 ]; then
    echo "# job $n · run $rid · trigger $trigger · timeout $(jf "$s" .timeout)"
    echo "cd $(q "$cwd")"
    local p; for p in "${pre[@]+"${pre[@]}"}"; do echo "bash -c $(q "$p")"; done
    printf 'env'; printf ' %q' "${env[@]}"; printf ' \\\n  timeout %s ' "$tsec"
    local a=(); while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" "$sid" "$(jf "$s" .prompt)")
    printf '%q ' "${a[@]}"; echo
    local t; for t in "${turns[@]+"${turns[@]}"}"; do
      a=(); while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" "$sid" "$t" resume)
      printf '  then: timeout %s ' "$tsec"; printf '%q ' "${a[@]}"; echo
    done
    echo "# record → $(sj_pretty_path "$rec") → archive $here/jobs/$n/$rid.run"
    if [ -n "$(jf "$s" .on_failure)" ]; then
      a=(); while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" '<new-session-uuid>' "$(jf "$s" .on_failure)")
      printf '# on failure or timeout: timeout %s ' "$ONFAIL_TIMEOUT"; printf '%q ' "${a[@]}"; echo
    fi
    [ -n "$(notify_cmd "$s")" ] && echo "# notify: $(notify_cmd "$s") < record"
    return 0
  fi

  mkdir -p "$work" || die "cannot create $work"
  local start status=ok reason="" end rc=0 stage="" codes=()
  start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local lock="$dir/.lock"
  if ! lock_take "$lock"; then
    status=skipped reason="overlap: run $(cat "$lock/run" 2>/dev/null || echo '?') still going"; rmdir "$work" 2>/dev/null
  else
    echo "$rid" > "$lock/run"
    # shellcheck disable=SC2064  # expanded now: $lock is local and gone by EXIT
    trap "rm -rf $(q "$lock")" EXIT
    if [ ! -d "$cwd" ]; then status=failed reason="no folder $cwd"; fi
    local p
    for p in "${pre[@]+"${pre[@]}"}"; do
      [ "$status" = ok ] || break
      ( cd "$cwd" && export "${env[@]}" && bash -c "$p" ) >> "$work/pre.log" 2>&1 || { status=failed stage=pre reason="pre failed: $p"; }
    done
    local -a a=()
    if [ "$status" = ok ] && [ "$(jf "$s" '.steps | length')" -gt 0 ]; then
      # A workflow: bin/sj-flow.sh coordinates its steps; its result is the run's status.
      printf '%s' "$s" > "$work/spec.json"
      ( cd "$cwd" && export "${env[@]}" && bash "$APP/bin/sj-flow.sh" "$work/spec.json" "$work" ) \
        >> "$work/flow.log" 2>> "$work/stderr.log" </dev/null
      rc=$?; codes+=("$rc"); stage=flow
      status="$(jq -r '.status // empty' "$work/flow.result" 2>/dev/null)"; reason="$(jq -r '.reason // empty' "$work/flow.result" 2>/dev/null)"
      [ -n "$status" ] || { status=failed reason="the coordinator ended without a result (exit $rc)"; }
    elif [ "$status" = ok ]; then
      while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" "$sid" "$(jf "$s" .prompt)")
      ( cd "$cwd" && export "${env[@]}" && sj_timeout "$tsec" "${a[@]}" ) >> "$stream" 2>> "$work/stderr.log" </dev/null
      rc=$?; codes+=("$rc"); stage=prompt
      local t
      for t in "${turns[@]+"${turns[@]}"}"; do
        [ "$rc" = 0 ] || break
        a=(); while IFS= read -r w; do a+=("$w"); done < <(claude_argv "$s" "$sid" "$t" resume)
        ( cd "$cwd" && export "${env[@]}" && sj_timeout "$tsec" "${a[@]}" ) >> "$stream" 2>> "$work/stderr.log" </dev/null
        rc=$?; codes+=("$rc"); stage=turn
      done
      case "$rc" in
        0) ;;
        124|137) status=timeout reason="timed out after $(jf "$s" .timeout) ($stage)" ;;
        *) status=failed reason="claude exited $rc ($stage)" ;;
      esac
    fi
  fi
  end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$dir"
  local meta; meta="$(jq -n --arg job "$n" --arg run "$rid" --arg host "$here" --arg trigger "$trigger" \
    --arg start "$start" --arg finish "$end" --arg status "$status" --arg reason "$reason" --arg session "$sid" \
    --arg cwd "$cwd" --arg model "$(jf "$s" .model)" --arg stderr "$(tail -c 2000 "$work/stderr.log" 2>/dev/null)" \
    --argjson codes "$(printf '%s\n' "${codes[@]+"${codes[@]}"}" | jq -s 'map(select(. != null))' 2>/dev/null || echo '[]')" \
    '{job:$job, run:$run, host:$host, trigger:$trigger, start:$start, "end":$finish, status:$status,
      reason:$reason, session:$session, cwd:$cwd, model:$model, exit_codes:$codes, stderr:$stderr}')"
  printf '%s' "$meta" > "$dir/.$rid.meta"
  python3 "$APP/bin/sj-job.py" record "$dir/.$rid.meta" "$stream" > "$rec.tmp" 2>/dev/null && mv -f "$rec.tmp" "$rec" \
    || printf '%s\n' "$meta" > "$rec"
  rm -f "$dir/.$rid.meta" "$rec.tmp"
  if [ -f "$work/flow.result" ]; then   # a workflow's steps and decisions, its PR, and the reason as its result
    jq --slurpfile ev "$work/flow.jsonl" --slurpfile res "$work/flow.result" \
      '. + {flow: $ev, pr: $res[0].pr, task_session: $res[0].task_session}
       | if (.result // "") == "" then .result = ([$res[0].reason, $res[0].pr] | map(select(. != "")) | join("\n")) else . end' \
      "$rec" > "$rec.f" 2>/dev/null && mv -f "$rec.f" "$rec"; rm -f "$rec.f"
  fi
  status="$(jq -r .status "$rec" 2>/dev/null || echo "$status")"
  if [ -n "$(jf "$s" .on_failure)" ] && { [ "$status" = failed ] || [ "$status" = timeout ]; }; then
    run_on_failure "$s" "$rec" "$work" "$cwd" "$dir/$rid.on_failure.stream" "$stream" "${env[@]}"
    [ -s "$dir/$rid.on_failure.stream" ] && ship "$dir/$rid.on_failure.stream" "$here/jobs/$n/$rid.on_failure.stream"
  fi
  joblog_write "$rec" "$work" "$dir/$rid.log"
  joblog_prune "$n"
  ship "$rec" "$here/jobs/$n/$rid.run"
  [ -s "$stream" ] && ship "$stream" "$here/jobs/$n/$rid.stream"
  ship "$dir/$rid.log" "$here/jobs/$n/$rid.log"
  ship "$(sj_runs_dir)/jobs.log" "$here/jobs/jobs.log"

  local nfy; nfy="$(notify_cmd "$s")"
  if [ -n "$nfy" ]; then
    # Push and the bell are off for the agent, not for the report about it.
    ( cd "$cwd" 2>/dev/null || cd "$HOME"; export "${env[@]}"; unset SCRUBJAY_PUSH SCRUBJAY_NOTIFY
      sj_timeout "$NOTIFY_TIMEOUT" bash -c "$nfy" ) < "$rec" >> "$dir/notify.log" 2>&1 \
      || say "notify failed (see $(sj_pretty_path "$dir/notify.log"))"
  fi
  status="$(jq -r .status "$rec" 2>/dev/null || echo "$status")"
  say "$n · $rid · $status${reason:+ · $reason}"
  case "$status" in ok|skipped|escalated) return 0 ;; timeout) return 124 ;; *) return 1 ;; esac
}

# ---- reading runs -------------------------------------------------------------------------------
last_run() {  # run ids start with the time, so the last in glob order is the latest
  local f last=""; for f in "$(sj_runs_dir)/$1"/*.run; do [ -f "$f" ] && last="$f"; done; printf '%s' "$last"
}

next_due() {  # next_due <name> — the timer's next elapse, or empty
  sj_has "$SYSTEMCTL" || return 0
  "$SYSTEMCTL" --user show "$(unit_name "$1").timer" -p NextElapseUSecRealtime --value 2>/dev/null | grep -Ev '^(n/a)?$' || true
}

cmd_status() {
  local names=("$@") n r
  [ ${#names[@]} -gt 0 ] || while IFS= read -r n; do names+=("$n"); done < <(job_names)
  printf '%-28s %-9s %-20s %-8s %s\n' JOB LAST STARTED TOOK NEXT
  for n in "${names[@]+"${names[@]}"}"; do
    r="$(last_run "$n")"
    if [ -n "$r" ]; then
      jq -r --arg n "$n" --arg next "$(next_due "$n")" '
        def secs: (sub("Z$"; "") + "Z") | fromdateiso8601? // 0;
        [$n, .status, (.start | sub("T"; " ") | sub("Z"; "")),
         (((.end | secs) - (.start | secs)) | "\(. / 60 | floor)m\(. % 60)s"), ($next // "")] | @tsv' "$r" \
        | awk -F'\t' '{ printf "%-28s %-9s %-20s %-8s %s\n", $1, $2, $3, $4, $5 }'
    else
      printf '%-28s %-9s %-20s %-8s %s\n' "$n" '-' '-' '-' "$(next_due "$n")"
    fi
  done
}

cmd_log() {
  local n="${1:?usage: sj job log <name> [<run-id>]}" r
  if [ -n "${2:-}" ]; then r="$(sj_runs_dir)/$n/$2.run"; else r="$(last_run "$n")"; fi
  [ -f "$r" ] || die "no run record for $n${2:+ · $2} here"
  jq . "$r"
}

# ---- systemd user units --------------------------------------------------------------------------
# One systemd word, quoted: a path with spaces stays one word, and % is not a specifier.
sd_q() { local v="${1//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//%/%%}"; printf '"%s"' "$v"; }

# No start timeout of its own: the script times each claude call, and a unit limit shorter than the
# whole run (pre + prompt + every turn + notify) would kill it before it writes its record.
# The PATH a unit runs with: the caller's, plus claude's own folder and ~/.local/bin, so an install
# from a shell with systemd's minimal PATH still finds claude (that failed with exit 127).
unit_path() {
  local p="$PATH" d c
  c="$(type -P "$CLAUDE_BIN" 2>/dev/null || true)"
  for d in "$HOME/.local/bin" ${c:+"$(dirname "$c")"}; do
    case ":$p:" in *":$d:"*) ;; *) p="$d:$p" ;; esac
  done
  printf '%s' "$p"
}
service_text() {  # service_text <name>
  cat <<UNIT
[Unit]
Description=scrubjay job $1
After=network-online.target

[Service]
Type=oneshot
Environment=$(sd_q "PATH=$(unit_path)")
ExecStart=$(sd_q "$APP/bin/sj-job.sh") run $1 --trigger schedule
TimeoutStartSec=infinity
UNIT
}
timer_text() {  # timer_text <name> <oncalendar>
  cat <<UNIT
[Unit]
Description=scrubjay job $1 timer

[Timer]
OnCalendar=$2
Persistent=true

[Install]
WantedBy=timers.target
UNIT
}

run_or_echo() { if [ "$DRY" = 1 ]; then printf '+ %s\n' "$*"; else "$@"; fi; }

cmd_install() {
  DRY=0; [ "${1:-}" = --dry-run ] && DRY=1
  local here n s want=() changed=0; here="$(sj_host)"
  for n in $(job_names); do
    s="$(sj_job_get "$n" 2>/dev/null)" || { say "skipping $n: the spec does not read (sj job show $n)"; continue; }
    if [ "$(jf "$s" .host)" != "$here" ] || [ "$(jf "$s" .enabled)" != true ]; then continue; fi
    local when; when="$(jf "$s" .when)"
    [ -n "$when" ] || continue   # no schedule: run by hand (sj job run)
    if sj_has systemd-analyze && ! systemd-analyze calendar "$when" >/dev/null 2>&1; then
      say "skipping $n: systemd does not read when = \"$when\""; continue
    fi
    want+=("$n")
    local u; u="$(unit_name "$n")"
    if [ "$DRY" = 1 ]; then
      echo "# $UNIT_DIR/$u.service"; service_text "$n"
      echo "# $UNIT_DIR/$u.timer"; timer_text "$n" "$when"
    else
      mkdir -p "$UNIT_DIR"
      service_text "$n" > "$UNIT_DIR/$u.service"
      timer_text "$n" "$when" > "$UNIT_DIR/$u.timer"
    fi
    changed=1
  done
  # Ours for jobs that are gone, disabled, or moved to another host.
  local f base keep
  for f in "$UNIT_DIR"/scrubjay-job-*.timer; do
    [ -f "$f" ] || continue
    base="$(basename "$f" .timer)"; keep=0
    for n in "${want[@]+"${want[@]}"}"; do [ "$base" = "$(unit_name "$n")" ] && keep=1; done
    [ "$keep" = 1 ] && continue
    run_or_echo "$SYSTEMCTL" --user disable --now "$base.timer"
    run_or_echo rm -f "$UNIT_DIR/$base.timer" "$UNIT_DIR/$base.service"
    changed=1
  done
  [ "$changed" = 1 ] && run_or_echo "$SYSTEMCTL" --user daemon-reload
  for n in "${want[@]+"${want[@]}"}"; do run_or_echo "$SYSTEMCTL" --user enable --now "$(unit_name "$n").timer"; done
  [ ${#want[@]} -gt 0 ] || say "no enabled jobs for $here"
  linger_hint
}

# A user timer only fires while the user has a manager running: after a reboot, with nobody logged
# in, that takes linger. Enabling it needs root, so this says how rather than doing it.
linger_hint() {
  sj_has loginctl || return 0
  [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ] && return 0
  say "linger is off: timers stop when you log out and do not fire after a reboot until you log in."
  say "  turn it on once (root):  sudo loginctl enable-linger $(id -un)"
}

cmd_remove() {
  local n="" DRY=0
  for a in "$@"; do case "$a" in --dry-run) DRY=1 ;; *) n="$a" ;; esac; done
  [ -n "$n" ] || die "usage: sj job remove <name> [--dry-run]" 2
  local u; u="$(unit_name "$n")"
  run_or_echo "$SYSTEMCTL" --user disable --now "$u.timer"
  run_or_echo rm -f "$UNIT_DIR/$u.timer" "$UNIT_DIR/$u.service"
  run_or_echo "$SYSTEMCTL" --user daemon-reload
}

# The workflow editor's commands (bin/sj-flowedit.py does the work): /sjview calls these, and so will a
# desktop app, so no window holds logic of its own. A save is checked as the runner reads it, then
# published like any other data-repo change.
cmd_edit() {  # cmd_edit <sub> …
  local sub="${1:-}" FE="$APP/bin/sj-flowedit.py" jd; shift || true
  jd="$(sj_jobs_dir)" || die "no data repo" 1
  case "$sub" in
    show) local n="${1:?usage: sj job edit show <name>}"; valid_name "$n"
          python3 "$FE" bundle "$jd/$n.toml" "$(sj_runs_dir)" ;;
    save) local n="${1:?usage: sj job edit save <name> [--new] [--if-mtime N] < spec.json}"; shift; valid_name "$n"; mkdir -p "$jd"
          python3 "$FE" save "$jd/$n.toml" "$@" || exit 2
          sj_data_push "jobs: $n (workflow editor)" >/dev/null 2>&1 &
          say "saved $(sj_pretty_path "$jd/$n.toml")" ;;
    profile-save) local p="${1:?usage: sj job edit profile-save <profile> [--new] [--from <profile>] [--if-mtime N] < profile.json}" a; shift; valid_name "$p"
          local -a xs=()   # --from takes a profile's name, not a path
          while [ $# -gt 0 ]; do a="$1"; shift
            if [ "$a" = --from ]; then valid_name "${1-}"; xs+=(--from "$jd/profiles/$1.json"); shift; else xs+=("$a"); fi; done
          mkdir -p "$jd/profiles"; python3 "$FE" profile-save "$jd/profiles/$p.json" "${xs[@]+"${xs[@]}"}" || exit 2
          sj_data_push "jobs: profile $p (workflow editor)" >/dev/null 2>&1 &
          say "saved $(sj_pretty_path "$jd/profiles/$p.json")" ;;
    perm) local n="${1:?usage: sj job edit perm <name> <command> [--rules -]}" c="${2:?a command}" s prof cwd; shift 2; valid_name "$n"
          s="$(sj_job_get "$n")" || exit $?
          prof="$(jf "$s" '(.steps[0].profile // "") as $p | if $p != "" then $p else .profile end')"; cwd="$(jf "$s" .cwd)"
          python3 "$FE" perm "$c" ${prof:+--profile "$prof"} --cwd "$cwd" "$@" ;;
    *) die "usage: sj job edit show|save|profile-save|perm …" 2 ;;
  esac
}
valid_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "'$1' is not a name (a-z, 0-9, -)" 2; }

# A /flow-<name> skill per workflow: Claude Code's / menu lists them with their description, so the
# menu is the picker. Only you start one (disable-model-invocation): loading it runs the command, and a
# model that loaded it on its own would start an unattended run. Machine-local, written by claude-sync.
flow_skill() {  # flow_skill <spec-json> <name> — the SKILL.md text
  local s="$1" n="$2" desc hint run
  desc="$(jf "$s" .description)"; hint="$(jf "$s" .args)"
  run="bash $(q "$APP/bin/sj-job.sh") run --detach $n"
  printf -- '---\nname: flow-%s\ndescription: %s\n' "$n" "$(jq -n --arg d "workflow: ${desc:-$n}" '$d')"
  [ -n "$hint" ] && printf 'argument-hint: %s\n' "$(jq -n --arg h "$hint" '$h')"
  printf 'disable-model-invocation: true\nallowed-tools: Bash(%s:*)\n---\n' "$run"
  # The arguments never go into a `!` line: Claude Code pastes them in as text, so a # or a ' would
  # cut or break the shell line. The model quotes them as one word instead.
  cat <<EOF
The user started the scrubjay workflow **$n**. Its arguments, as typed: <args>\$ARGUMENTS</args>

Start it with exactly one Bash call and nothing else:

    $run

If the arguments are not empty, append \` -- \` and the arguments as one single-quoted shell word,
each \`'\` inside written as \`'\\''\`. For example: \`$run -- 'fix #166, don'\\''t merge'\`.

The run starts in the background, detached from this session. Show the command's output as it is,
then one line on how to follow it: \`/sjjob status $n\` or \`/sjjob log $n\`; its result also arrives
as a push. Do not start it again, and do none of the workflow's work yourself.
EOF
}

cmd_flows() {  # cmd_flows — what /sjflow routes to and drafts with: this host's workflows, where specs go
  local n s here; here="$(sj_host)"
  printf 'host: %s\napp: %s\njobs: %s\ntemplates: %s\n\n' "$here" "$APP" "$(sj_jobs_dir)" "$APP/skeleton/data/jobs/profiles"
  for n in $(job_names); do
    s="$(sj_job_get "$n" 2>/dev/null)" || continue
    [ "$(jf "$s" '.steps | length')" -gt 0 ] && [ "$(jf "$s" .host)" = "$here" ] || continue
    printf '/flow-%s %s\n    %s\n' "$n" "$(jf "$s" .args)" "$(jf "$s" .description)"
  done
}

cmd_skills() {  # cmd_skills <dir> — a flow-<name>/SKILL.md for each workflow this host runs; stale ones go
  local out="${1:?usage: sj job skills <dir>}" here f n s d keep=" "
  here="$(sj_host)"; mkdir -p "$out" || return 1
  for f in "$(sj_jobs_dir)"/*.toml; do
    [ -f "$f" ] || continue; n="$(basename "$f" .toml)"
    s="$(sj_job_get "$n" 2>/dev/null)" || continue
    [ "$(jf "$s" '.steps | length')" -gt 0 ] && [ "$(jf "$s" .host)" = "$here" ] || continue
    keep="$keep$n "; d="$out/flow-$n"; mkdir -p "$d"
    flow_skill "$s" "$n" > "$d/SKILL.md.tmp" && mv -f "$d/SKILL.md.tmp" "$d/SKILL.md"
  done
  for d in "$out"/flow-*/; do
    d="${d%/}"; [ -d "$d" ] || continue; n="${d##*/flow-}"
    case "$keep" in *" $n "*) ;; *) rm -f "$d/SKILL.md"; rmdir "$d" 2>/dev/null ;; esac
  done
  return 0
}

cmd_toggle() {  # cmd_toggle enable|disable <name>
  local n="${2:?usage: sj job $1 <name>}" u; u="$(unit_name "$n")"
  [ -f "$UNIT_DIR/$u.timer" ] || die "no timer for $n here: sj job install first"
  DRY=0
  if [ "$1" = enable ]; then run_or_echo "$SYSTEMCTL" --user enable --now "$u.timer"
  else run_or_echo "$SYSTEMCTL" --user disable --now "$u.timer"; fi
}

[ "${SJ_JOB_LIB:-0}" = 1 ] && return 0 2>/dev/null || true

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  list|ls)  cmd_list ;;
  show)     cmd_show "$@" ;;
  run)      cmd_run "$@" ;;
  status)   cmd_status "$@" ;;
  log)      cmd_log "$@" ;;
  install)  cmd_install "$@" ;;
  remove)   cmd_remove "$@" ;;
  enable|disable) cmd_toggle "$cmd" "$@" ;;
  edit)     cmd_edit "$@" ;;
  skills)   cmd_skills "$@" ;;
  flows)    cmd_flows ;;
  # /sjjob passes its arguments as they are: nothing is status, and a run never blocks the session.
  slash)    case "${1:-}" in
              '') cmd_status ;;
              run) shift; dry=0   # --dry-run counts only before --, not inside the run's arguments
                   for a in "$@"; do [ "$a" = -- ] && break; [ "$a" = --dry-run ] && dry=1; done
                   if [ "$dry" = 1 ]; then cmd_run "$@"; else cmd_run --detach "$@"; fi ;;
              *) exec bash "${BASH_SOURCE[0]}" "$@" ;;
            esac ;;
  help|-h|--help|'') usage ;;
  *) die "unknown command '$cmd' (list, show, run, status, log, install, remove, enable, disable, edit, skills, flows)" 2 ;;
esac
