#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Tell the human an agent wants them: a turn finished, or it is asking for a permission.
#
#   usage: sj-notify.sh <pid>      ring the terminal that process runs in
#          sj-notify.sh test       ring the terminal this runs in, now
#          sj-notify.sh push <sid> <idle|waiting> <pid|-> <cwd|-> <turn-seconds>
#                                  push to the phone, if nobody is looking (bin/sj-live.sh calls this)
#          sj-notify.sh job        a job run's record on stdin → one push, if it is worth one
#                                  (bin/sj-job.sh, for a spec without its own notify)
#          sj-notify.sh test-push  send a test push now and say whether the server took it
#          sj-notify.sh health     0 when the ntfy server answers its health check (posts nothing)
#          sj-notify.sh setup [url]
#                                  turn the push on: server URL and topic into the config (a random
#                                  topic unless SCRUBJAY_NTFY_TOPIC is set), check the server, print
#                                  the phone's steps. Re-runnable; keeps a topic already there
#
# bin/sj-live.sh calls it when a lease goes to idle or waiting from a turn, so every harness that keeps
# a lease notifies without code of its own.
#
# The bell, with SCRUBJAY_NOTIFY=on (env or ~/.config/scrubjay/config): a BEL written to the agent's own
# terminal rather than a sound played here, since the sound has to come from where the human sits,
# which over SSH is another machine. Every layer passes a bell on — tmux (bell-action any, its
# default), SSH, and the terminal emulator, which makes the sound. nvim's :terminal passes it on only
# when 'belloff' leaves out "term"; its default "all" swallows it. No terminal (claude -p, opencode
# run): nothing.
#
# The push, with an ntfy server (SCRUBJAY_NTFY_URL, SCRUBJAY_NTFY_TOPIC, optional SCRUBJAY_NTFY_TOKEN):
# for when nobody is at any terminal. SCRUBJAY_PUSH=detached (the default once URL and topic are set)
# pushes only for an agent in a tmux session no client is attached to; always pushes whatever it runs
# in; off never. Pushed: a permission prompt (priority high), and a turn ending that lasted at least
# SCRUBJAY_PUSH_MIN_TURN seconds (300) with the start of the agent's last reply. One push per session
# per change, and the same kind again for that session within 10 minutes is dropped.
#
# A tap on the push opens the session. A Claude session with Remote Control (bin/sj-keep.sh,
# SCRUBJAY_CLAUDE_RC=on) opens at claude.ai/code/<id>: the Claude app, where its prompt can be
# answered. The id is the registry's bridgeSessionId (~/.claude/sessions/<pid>.json), which Claude
# Code does not document — without it, the push falls back. Otherwise, and as a "Terminal" button
# beside it, SCRUBJAY_PUSH_SSH_URL: this host in an SSH app on the phone (ssh://user@host:port), where
# the push's `attach:` line gets you in.
#
# Quiet hours: SCRUBJAY_QUIET_HOURS=22:00-07:00 (local time; a window may wrap midnight) — neither the
# bell nor a push in that window. They are dropped, not held for the morning. test and test-push still
# go out: you asked for them. A malformed value is ignored (sj-doctor says so).
#
# The topic is a capability — whoever knows it can read and publish — so it travels in the request
# body, never on a command line, and is never printed. It never prints (but test-push) and never fails
# a hook.
set -uo pipefail

APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEDUPE=600

# quiet_now — 0 inside SCRUBJAY_QUIET_HOURS. SJ_NOTIFY_NOW=HH:MM stands in for the clock in tests.
quiet_now() {
  local q="${SCRUBJAY_QUIET_HOURS:-}" from to now
  [ -n "$q" ] || return 1
  from="$(sj_quiet_minutes "${q%%-*}")" && to="$(sj_quiet_minutes "${q#*-}")" || return 1
  now="$(sj_quiet_minutes "${SJ_NOTIFY_NOW:-$(date +%H:%M)}")" || return 1
  if [ "$from" -le "$to" ]; then [ "$now" -ge "$from" ] && [ "$now" -lt "$to" ]
  else [ "$now" -ge "$from" ] || [ "$now" -lt "$to" ]; fi
}

bell() {  # bell <tty>
  local t="$1" dev
  case "$t" in ''|'?'|'??') [ -z "${SJ_NOTIFY_DEV:-}" ] && return 0 ;; esac
  dev="${SJ_NOTIFY_DEV:-/dev/$t}"   # tests point this at a file
  [ -w "$dev" ] || return 0
  printf '\a' >> "$dev" 2>/dev/null
}

# ---- the push ----------------------------------------------------------------------------------
push_on() {  # 0 when a server and topic are configured and SCRUBJAY_PUSH is not off
  [ -n "${SCRUBJAY_NTFY_URL:-}" ] && [ -n "${SCRUBJAY_NTFY_TOPIC:-}" ] || return 1
  case "${SCRUBJAY_PUSH:-detached}" in detached|always) return 0 ;; *) return 1 ;; esac
}

# http <get|post> <path> [body-file] — the ntfy server's answer on stdout. curl, else wget (tests
# point SJ_NOTIFY_CURL / SJ_NOTIFY_WGET at stubs). The token goes in a header file, not argv, where
# anyone on the machine could read it from ps.
http() {
  local how="$1" path="$2" body="${3:-}" url="${SCRUBJAY_NTFY_URL%/}" curl="${SJ_NOTIFY_CURL:-curl}" \
        wget="${SJ_NOTIFY_WGET:-wget}" d rc=1
  d="$(umask 077; mktemp -d 2>/dev/null)" || return 1
  if [ -n "${SCRUBJAY_NTFY_TOKEN:-}" ]; then
    printf 'Authorization: Bearer %s\n' "$SCRUBJAY_NTFY_TOKEN" > "$d/hdr"
    printf 'header = Authorization: Bearer %s\n' "$SCRUBJAY_NTFY_TOKEN" > "$d/wgetrc"
  else
    : > "$d/hdr"; : > "$d/wgetrc"
  fi
  if command -v "$curl" >/dev/null 2>&1; then
    if [ "$how" = post ]; then
      sj_timeout 15 "$curl" -fsS -m 10 -H "@$d/hdr" -H 'Content-Type: application/json' \
        --data-binary "@$body" "$url/$path" 2>/dev/null; rc=$?
    else
      sj_timeout 10 "$curl" -fsS -m 5 -H "@$d/hdr" "$url/$path" 2>/dev/null; rc=$?
    fi
  elif command -v "$wget" >/dev/null 2>&1; then
    if [ "$how" = post ]; then
      sj_timeout 15 "$wget" -q -O - -T 10 -t 1 --config="$d/wgetrc" --header='Content-Type: application/json' \
        --post-file="$body" "$url/$path" 2>/dev/null; rc=$?
    else
      sj_timeout 10 "$wget" -q -O - -T 5 -t 1 --config="$d/wgetrc" "$url/$path" 2>/dev/null; rc=$?
    fi
  fi
  rm -rf "$d"
  return "$rc"
}

# send <title> <message> <priority 1-5> <tag> [click-url] [terminal-url] — 0 when the server took it.
# ntfy's JSON form: the topic is a field of the body, POSTed to the server's root. A terminal URL that
# is not already the click becomes a "Terminal" button.
send() {
  local d rc
  d="$(umask 077; mktemp -d 2>/dev/null)" || return 1
  jq -nc --arg topic "$SCRUBJAY_NTFY_TOPIC" --arg title "$1" --arg message "$2" --argjson priority "$3" --arg tag "$4" \
         --arg click "${5:-}" --arg term "${6:-}" \
    '{topic: $topic, title: $title, message: $message, priority: $priority, tags: [$tag]}
     + (if $click != "" then {click: $click} else {} end)
     + (if $term != "" and $term != $click then {actions: [{action: "view", label: "Terminal", url: $term}]} else {} end)' \
    > "$d/body" 2>/dev/null &&
    http post "" "$d/body" >/dev/null
  rc=$?
  rm -rf "$d"
  return "$rc"
}

# The start of the agent's last reply, on one line: a question and a handoff read differently.
# Claude's transcripts only, for now. Not sj_session_last_reply: that is the tail of every reply near
# the end, for a summary, where this wants the head of the last one.
excerpt() {  # excerpt <sid> <cwd>
  [ "$(sj_harness)" = claude ] || return 0
  local t r
  sj_load_adapter claude 2>/dev/null || return 0
  t="$(sjh_find_live_transcript "$2" "$1" 2>/dev/null)" || return 0
  r="$(tail -n 300 "$t" 2>/dev/null | jq -rs '[.[] | select(.type? == "assistant")
        | [.message.content[]? | select(.type? == "text") | .text] | join(" ") | select(. != "")] | last // empty' 2>/dev/null |
       tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//')"
  [ "${#r}" -gt 200 ] && r="${r:0:200}…"
  printf '%s' "$r"
}

# ssh_url — SCRUBJAY_PUSH_SSH_URL when it looks like a URL (scheme://…, no spaces or quotes)
ssh_url() {
  local u="${SCRUBJAY_PUSH_SSH_URL:-}"
  case "$u" in *[\"\'\`\ ]*) return 0 ;; [a-z]*://?*) printf '%s' "$u" ;; esac
}

# rc_url <pid> — the Claude Remote Control page of the session that process runs, if it has one
rc_url() {
  local reg id
  [ -n "$1" ] && [ "$(sj_harness)" = claude ] || return 0
  sj_load_adapter claude 2>/dev/null || return 0
  reg="$(sjh_config_dir 2>/dev/null)/sessions/$1.json"
  id="$(jq -r '.bridgeSessionId // empty' "$reg" 2>/dev/null)"
  case "$id" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  printf 'https://claude.ai/code/%s' "$id"
}

push() {  # push <sid> <state> <pid|-> <cwd|-> <turn-seconds>
  local sid="$1" state="$2" pid="$3" cwd="$4" turn="${5:-0}" mode line session="" attached=0 kind prio tag \
        min dir lts now title body proj how short rc term
  push_on || return 0
  quiet_now && return 0
  sj_load_keeper 2>/dev/null
  mode="${SCRUBJAY_PUSH:-detached}"
  [ "$pid" = - ] && pid=""; [ "$cwd" = - ] && cwd=""
  case "$sid" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  case "$turn" in ''|*[!0-9]*) turn=0 ;; esac
  if [ -n "$pid" ] && line="$(sj_keeper_place_of "$pid")"; then
    IFS=$'\t' read -r _ _ session attached <<<"$line"
    [ "$attached" -gt 0 ] 2>/dev/null && attached=1 || attached=0
  fi
  # Someone is looking (or could be, outside tmux): the bell is enough.
  [ "$mode" = always ] || { [ -n "$session" ] && [ "$attached" = 0 ]; } || return 0
  min="${SCRUBJAY_PUSH_MIN_TURN:-300}"; case "$min" in ''|*[!0-9]*) min=300 ;; esac
  case "$state" in
    waiting) kind=waiting; prio=4; tag=parrot ;;
    idle)    [ "$turn" -ge "$min" ] || return 0; kind=finished; prio=3; tag=hatched_chick ;;
    *) return 0 ;;
  esac
  # Once per session and kind within DEDUPE seconds. Claimed before the post, so a second hook racing
  # this one finds the claim.
  dir="$(sj_progress_dir)/notify"; mkdir -p "$dir" 2>/dev/null || return 0
  now="$(date +%s)"
  lts="$(cat "$dir/$sid.$kind.push" 2>/dev/null)"
  case "$lts" in ''|*[!0-9]*) lts=0 ;; esac
  [ $((now - lts)) -lt "$DEDUPE" ] && return 0
  printf '%s\n' "$now" > "$dir/$sid.$kind.push"
  find "$dir" -name '*.push' -mtime +7 -exec rm -f {} + 2>/dev/null

  short="${sid:0:8}"
  proj="$(basename "${cwd:-?}")"
  # The front door's own way back, once there is one (bin/sj.sh); tmux's otherwise.
  if [ -z "$session" ]; then how="not in tmux (pid ${pid:-?})"
  elif [ -f "$APP/bin/sj.sh" ] && grep -q 'attach' "$APP/bin/sj.sh" 2>/dev/null; then how="sj attach ${sid:0:8}"
  else how="$(sjk_attach_hint "$session")"; fi
  if [ "$kind" = waiting ]; then
    title="$proj on $(sj_host): waiting for a permission"
    body="An agent stopped at a permission prompt."
  else
    if [ "$turn" -ge 60 ]; then title="$proj on $(sj_host): your turn ($((turn / 60)) min of work)"
    else title="$proj on $(sj_host): your turn (${turn} s of work)"; fi
    sleep "${SJ_NOTIFY_SETTLE:-1}"   # the Stop hook can run a moment before the reply is on disk
    body="$(excerpt "$sid" "$cwd")"; [ -n "$body" ] || body="The agent finished a turn."
  fi
  rc="$(rc_url "$pid")"; term="$(ssh_url)"
  body="$body
folder: $(sj_pretty_path "${cwd:-?}")
session: $short${session:+ · tmux $session}
attach: $how${rc:+
claude: $rc}"
  if send "$title" "$body" "$prio" "$tag" "${rc:-$term}" "$term"; then
    printf '%s ok %s %s\n' "$now" "$kind" "$short" > "$dir/last"
  else
    printf '%s fail %s %s\n' "$now" "$kind" "$short" > "$dir/last"
  fi
  return 0
}

# job — a job run's record (bin/sj-job.sh) on stdin, as one push: the default `notify` of a spec that
# names none. Failed and timed-out runs, and ok runs whose last reply carries a URL (a PR, usually);
# never skipped ones. The record is the only source of a job's outcome: a keeper or an event stream
# that sees the run's terminal must not push for it again. In quiet hours it goes out at low priority,
# silent, rather than being dropped: a nightly run is the one nobody would hear about otherwise.
# 0 when sent or nothing to send; 1 when the server did not take it.
job() {
  local rec status url line title body prio tag term
  rec="$(cat)"
  status="$(jq -r '.status // ""' <<<"$rec" 2>/dev/null)" || return 0
  push_on || return 0
  # The PR the run made, else the first URL in its reply, without trailing punctuation.
  url="$(jq -r '.result // ""' <<<"$rec" | grep -Eo 'https?://[^[:space:]<>"`]+' | sed 's/[]).,;:!?>*_'"'"']*$//' \
    | awk '/\/pull\/[0-9]+$/ {print; exit} NR == 1 {first = $0} END {if (NR && first != "") print first}' | head -n 1)"
  case "$status" in
    failed)  title="failed";    prio=4; tag=dodo ;;
    timeout) title="timed out"; prio=4; tag=dodo ;;
    ok)      [ -n "$url" ] || return 0; title="done"; prio=3; tag=dove ;;
    escalated) title="needs you"; prio=4; tag=raising_hand ;;
    *) return 0 ;;
  esac
  quiet_now && prio=2
  title="job $(jq -r '.job // "?"' <<<"$rec") $title on $(jq -r '.host // "?"' <<<"$rec")"
  line="$(jq -r '.result // ""' <<<"$rec" | awk 'NF {print; exit}' | cut -c1-200)"
  # One line each: why, what it made or said, what the on_failure session found, where the record is.
  body="$(jq -r --arg url "$url" --arg line "$line" '[
      (if .status != "ok" and (.reason // "") != "" then .reason else empty end),
      (if $url != "" then $url elif $line != "" then $line else empty end),
      (if .on_failure then "on_failure (\(.on_failure.status // "?")): "
         + ((.on_failure.result // "") | gsub("\\s+"; " ") | .[0:300] | if . == "" then "no reply" else . end)
       else empty end),
      "sj job log \(.job) \(.run)"
    ] | join("\n")' <<<"$rec")"
  term="$(ssh_url)"
  send "$title" "$body" "$prio" "$tag" "${url:-$term}" "$term" && return 0
  echo "sj-notify: the push server at ${SCRUBJAY_NTFY_URL%/} did not take the job push" >&2
  return 1
}

# setup [url] — the config's URL and topic lines replaced in place (the commented examples included),
# else appended. The topic reaches awk through the environment, not argv, and is never printed: the
# human reads it from the config in a terminal of their own, so an agent driving this never sees it.
setup() {
  local url="${1:-${SCRUBJAY_NTFY_URL:-}}" topic="${SCRUBJAY_NTFY_TOPIC:-}" cfg="$HOME/.config/scrubjay/config" tmp
  # Both land in a `: "${VAR:=…}"` line the config sources, so nothing that could end the quotes.
  case "$url" in http://*|https://*) case "$url" in *[\"\'\`\$\\\ ]*) url="" ;; esac ;; *) url="" ;; esac
  [ -n "$url" ] || { echo "sj-notify: setup needs the ntfy server's URL (http:// or https://), e.g. setup http://192.168.1.10:8080" >&2; return 1; }
  case "$topic" in
    '') topic="sj-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" ;;
    *[!A-Za-z0-9_-]*) echo "sj-notify: SCRUBJAY_NTFY_TOPIC may hold only letters, digits, - and _" >&2; return 1 ;;
  esac
  mkdir -p "${cfg%/*}"; touch "$cfg"; chmod 600 "$cfg"
  tmp="$(umask 077; mktemp "$cfg.XXXXXX")" || return 1
  # shellcheck disable=SC2016  # the config's own ${VAR:=…} form, written as it is
  SJ_U="$url" SJ_T="$topic" awk '
    function line(k, v) { return ": \"${SCRUBJAY_NTFY_" k ":=" v "}\"" }
    /^#? *: "\$\{SCRUBJAY_NTFY_URL:=/   { if (!u++) print line("URL", ENVIRON["SJ_U"]);   next }
    /^#? *: "\$\{SCRUBJAY_NTFY_TOPIC:=/ { if (!t++) print line("TOPIC", ENVIRON["SJ_T"]); next }
    { print }
    END { if (!u) print line("URL", ENVIRON["SJ_U"]); if (!t) print line("TOPIC", ENVIRON["SJ_T"]) }
  ' "$cfg" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$cfg" || { rm -f "$tmp"; return 1; }
  echo "✓ phone push on: $url, topic in $(sj_pretty_path "$cfg") (${#topic} chars, not shown)"
  SCRUBJAY_NTFY_URL="$url"
  case "$(http get v1/health)" in
    *'"healthy":true'*) echo "✓ the server answers its health check" ;;
    *) echo "! the server at $url does not answer its health check from here — is ntfy running, and reachable?" ;;
  esac
  cat <<EOF

On your phone:
  1. Install the ntfy app (App Store, Google Play or F-Droid).
  2. Read the topic in a terminal of your own — not through an agent, and not pasted into a chat:
       grep SCRUBJAY_NTFY_TOPIC $(sj_pretty_path "$cfg")
  3. In the app: + → that topic → "Use another server" → $url
  4. The phone has to reach $url. Behind a VPN, keep the VPN always on (WireGuard on iOS: On-Demand).
     iPhone with a server of your own: the server needs upstream-base-url: "https://ntfy.sh" in its
     server.yml, or iOS shows a push only once the app is opened.
  5. Then: bash $(sj_pretty_path "$APP")/bin/sj-notify.sh test-push
EOF
}

case "${1:-}" in
  test) bell "$(ps -o tty= -p $$ 2>/dev/null | tr -d ' ')" ;;
  setup)
    . "$APP/bin/lib.sh"; sj_load_config
    setup "${2:-}" || exit 1 ;;
  push)
    shift; . "$APP/bin/lib.sh"; sj_load_config
    push "$@" >/dev/null 2>&1 ;;
  job)
    . "$APP/bin/lib.sh"; sj_load_config
    job || exit 1 ;;
  test-push|health)
    . "$APP/bin/lib.sh"; sj_load_config
    if [ -z "${SCRUBJAY_NTFY_URL:-}" ] || [ -z "${SCRUBJAY_NTFY_TOPIC:-}" ]; then
      echo "sj-notify: no push server — set SCRUBJAY_NTFY_URL and SCRUBJAY_NTFY_TOPIC in ~/.config/scrubjay/config" >&2
      exit 1
    fi
    if [ "$1" = health ]; then
      case "$(http get v1/health)" in *'"healthy":true'*) exit 0 ;; *) exit 1 ;; esac
    fi
    term="$(ssh_url)"; msg="A test push from sj-notify.sh test-push. Agents waiting for you will look like this."
    [ -n "$term" ] && msg="$msg
A tap opens this host in your SSH app ($term)."
    if send "scrubjay test from $(sj_host)" "$msg" 3 bird "$term"
    then echo "sj-notify: test push sent to ${SCRUBJAY_NTFY_URL%/} (topic hidden)"
    else echo "sj-notify: the push server at ${SCRUBJAY_NTFY_URL%/} did not take the test push" >&2; exit 1; fi ;;
  ''|*[!0-9]*) ;;
  *) . "$APP/bin/lib.sh"; sj_load_config
     quiet_now || bell "$(ps -o tty= -p "$1" 2>/dev/null | tr -d ' ')" ;;
esac
exit 0
