#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Verify that this machine's scrubjay is actually working — end to end, right now.
#
# Why this exists: scrubjay's subsystems are deliberately best-effort. A session must never be
# blocked because a NAS is asleep, so every hook call ends in `>/dev/null 2>&1 || true`. The cost
# of that design is that a machine can be silently degraded for weeks — relaying nothing, or
# publishing memory nowhere — while every session reports success. The breadcrumbs
# (sj_record_ship / sj_record_memory_sync) tell you about the LAST attempt; this tells you whether
# the wiring is sound BEFORE you rely on it.
#
#   usage: bin/sj-doctor.sh [--quiet] [--list] [--push] [section…]
#   exit:  0 = everything checked is healthy, 1 = at least one FAIL, 2 = bad usage
#
# With no section names it checks everything. Name one or more to check just those — the same
# positional style as tests/run.sh. That matters because the network probes are the slow part:
# when memory is the suspect there is no reason to wait on an ssh round-trip to the relay.
#
#   bin/sj-doctor.sh                 # everything
#   bin/sj-doctor.sh memory          # just cross-machine memory
#   bin/sj-doctor.sh memory relay    # the two that talk to the receiver
#
# --push also sends a test push to the phone (SCRUBJAY_NTFY_*); without it the push server is only
# asked for its health, so a doctor run never buzzes anyone.
#
# Read-only by contract: it inspects config, git refs and reachability. It never writes to a repo,
# never pushes, never installs, never edits authorized_keys. Safe to run at any time, and safe for
# an agent to run unprompted.
set -uo pipefail

APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"; sj_load_config

# The section list is the contract: `--list` prints it, the arg parser validates against it, and
# adding a check means adding a `doctor_<name>` function and one line here.
SECTIONS="config data memory relay harnesses sessions jobs outcomes"
section_desc() {
  case "$1" in
    config)    printf 'host name, backend value, config file' ;;
    data)      printf 'the scrubjay-data clone: readable, reachable, nothing unpushed' ;;
    memory)    printf 'the memory clone: right remote, right branch, nothing unpublished' ;;
    relay)     printf 'the transcript relay for this backend is reachable' ;;
    harnesses) printf 'each configured harness has an adapter and a config dir; shell integration, keep' ;;
    sessions)  printf 'sessions on this disk that never reached the catalogue' ;;
    jobs)      printf "this host's jobs: spec reads, timer installed, linger on, last run" ;;
    outcomes)  printf 'what the last ship / memory sync actually did' ;;
  esac
}

QUIET=0; WANT=""; PUSH_TEST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --quiet) QUIET=1 ;;
    --push)  PUSH_TEST=1 ;;
    --list)  for s in $SECTIONS; do printf '%-10s %s\n' "$s" "$(section_desc "$s")"; done; exit 0 ;;
    -h|--help)
      awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*) printf 'sj-doctor: unknown option %s (try --help)\n' "$1" >&2; exit 2 ;;
    *)
      # An unrecognised section is a usage error, not something to skip quietly — a typo must not
      # look like a clean bill of health for a check that never ran.
      case " $SECTIONS " in
        *" $1 "*) WANT="${WANT:+$WANT }$1" ;;
        *) printf 'sj-doctor: no such section '\''%s'\''. Available: %s\n' "$1" "$SECTIONS" >&2; exit 2 ;;
      esac ;;
  esac
  shift
done
[ -n "$WANT" ] || WANT="$SECTIONS"

_pass=0; _fail=0; _note=0
ok()   { _pass=$((_pass+1)); [ "$QUIET" = 1 ] || printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { _fail=$((_fail+1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      fix: %s\n' "$2"; return 0; }
note() { _note=$((_note+1)); [ "$QUIET" = 1 ] || printf '  \033[33m-\033[0m %s\n' "$1"; }
head_() { [ "$QUIET" = 1 ] || printf '\n\033[1m%s\033[0m\n' "$1"; }

# git reachability without hanging on a sleeping NAS or a DDNS that no longer resolves
git_reachable() {  # git_reachable <remote>
  GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=8' \
    sj_timeout 20 git ls-remote "$1" HEAD >/dev/null 2>&1
}
relay_ssh() { sj_timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=8 "$1" true >/dev/null 2>&1; }
# A key that authenticates says nothing about whether rsync can WRITE: the receiver may run another
# rsync version, refuse an option, or lack permission. So ship a tiny probe file the real way, twice —
# the first call creates it, the second must REPLACE it, which is what every session after the first
# does (the case that broke silently for a newer rsync sender against an older receiver). Same transport
# code as session-end. Leaves one small file, <host>/.sj-doctor-probe, in the archive.
# Only run once the key is known to authenticate (the transport's ssh has no BatchMode), and under a
# timeout, so a slow or hung receiver cannot stall the doctor.
relay_write() {
  local d rc=0; d="$(mktemp -d)" || return 1
  date -u +%FT%TZ > "$d/.sj-doctor-probe"
  # The second ship must carry a CHANGED file: an identical one passes rsync's size+mtime quick
  # check and is skipped, so nothing would be replaced and the probe would prove nothing.
  # The config's `: "${VAR:=…}"` lines do not export, so hand the target and key to the child shell
  # explicitly — without them transport_ship reports "backend inactive" and returns 0 (a false pass).
  SCRUBJAY_WG_TARGET="${SCRUBJAY_WG_TARGET:-}" SCRUBJAY_WG_SSHKEY="${SCRUBJAY_WG_SSHKEY:-}" \
  sj_timeout 60 bash -c '[ -n "$SCRUBJAY_WG_TARGET" ] || exit 1
    . "$1/hooks/transports/rsync-wg.sh" || exit 1
    transport_ship "$2" "$3" || exit $?
    echo replaced >> "$2"; touch -d "@$(( $(date +%s) + 2 ))" "$2"
    transport_ship "$2" "$3"' _ "$APP" "$d/.sj-doctor-probe" "$(sj_host)/.sj-doctor-probe" \
    </dev/null >/dev/null 2>&1 || rc=$?
  rm -rf "$d"; return $rc
}

# Each network probe is a full round-trip and none depends on another, so they all start together
# in the background (see "start the network probes" below) and each section collects its own
# result with `probed`. A probe that was never started runs inline, so every section stands alone.
probe()  { local n="$1"; shift; "$@" >/dev/null 2>&1 & eval "_probe_$n=\$!"; }
probed() {  # probed <name> <cmd…> — exit status of probe <name>, or of <cmd…> if none was started
  local n="$1" p; shift; eval "p=\${_probe_$n:-}"
  if [ -n "$p" ]; then wait "$p"; else "$@"; fi
}

# Resolved once, up here rather than inside doctor_config: every section must stand alone, or
# `sj-doctor.sh relay` would abort on an unbound $backend under `set -u`.
backend="${SCRUBJAY_TRANSCRIPT_BACKEND:-off}"

# ── config ─────────────────────────────────────────────────────────────────────────────────────
doctor_config() {
  head_ "config"
  host="$(sj_host)"
  [ -n "$host" ] && ok "host name: $host" || bad "no host name" "set SCRUBJAY_HOST in ~/.config/scrubjay/config"
  case "$backend" in
    git|rsync-wg|local|off) ok "transcript backend: $backend" ;;
    *) bad "unknown transcript backend '$backend'" "use one of: git, rsync-wg, local, off" ;;
  esac
  [ -f "$HOME/.config/scrubjay/config" ] && ok "config file present" \
    || note "no ~/.config/scrubjay/config — running on defaults (bin/onboard.sh writes one)"
}

# ── data repo (config sync) ────────────────────────────────────────────────────────────────────
doctor_data() {
  head_ "config sync (scrubjay-data)"
  data="$(sj_data 2>/dev/null || true)"
  if [ -z "$data" ] || [ ! -d "$data" ]; then
    bad "data repo not found${data:+ at $data}" "run bin/onboard.sh"
  elif [ ! -d "$data/.git" ]; then
    note "data dir is not a git clone — config is machine-local only"
  else
    ok "data repo: $(sj_pretty_path "$data")"
    # A corrupt object store is invisible until something tries to commit; a power cut during a
    # session-end write is enough to cause it, and every later sync then fails silently.
    if sj_timeout 30 git -C "$data" rev-parse HEAD >/dev/null 2>&1; then ok "object store readable"
    else bad "data repo is corrupt (HEAD unreadable)" "re-clone it: the working tree is intact, so clone fresh and move .git across"; fi
    if r="$(git -C "$data" remote get-url origin 2>/dev/null)" && [ -n "$r" ]; then
      if probed data git_reachable "$r"; then ok "origin reachable"
      else bad "origin unreachable: $r" "check network/SSH key, then: git -C '$data' fetch"; fi
      b="$(git -C "$data" branch --show-current 2>/dev/null)"; b="${b:-main}"
      if n="$(git -C "$data" rev-list --count "origin/$b..$b" 2>/dev/null)" && [ "${n:-0}" -gt 0 ]; then
        bad "$n local commit(s) never pushed" "git -C '$data' pull --rebase && git -C '$data' push"
      else ok "no unpushed local commits"; fi
    else note "no origin — data repo is local-only"
    fi
  fi
}

# ── cross-machine memory ───────────────────────────────────────────────────────────────────────
doctor_memory() {
  # Every check here maps to a real silent failure. Memory is the subsystem where "best-effort"
  # hurt most: it publishes from a SessionEnd hook, so nothing it says ever reaches a human.
  head_ "cross-machine memory"
  mem="$(sj_memory)"; mrem="$(sj_memory_remote)"
  if [ -z "$mrem" ]; then
    note "memory sync is off (no SCRUBJAY_MEMORY_REMOTE) — memories stay on this machine"
  elif [ ! -d "$mem/.git" ]; then
    bad "memory remote is set but there is no clone at $(sj_pretty_path "$mem")" "bin/memory-sync.sh pull"
  else
    ok "memory clone: $(sj_pretty_path "$mem")"
    cur="$(git -C "$mem" remote get-url origin 2>/dev/null || true)"
    if [ "$cur" = "$mrem" ]; then ok "origin matches the configured remote"
    else bad "origin '$cur' != configured '$mrem'" "bin/memory-sync.sh reconciles this on its next run"; fi
    b="$(git -C "$mem" branch --show-current 2>/dev/null)"; b="${b:-main}"
    # A repo on `master` against a `main` bare repo can never reconcile — pull and push both match
    # nothing, forever, without erroring in a way anyone sees.
    if [ "$b" = main ]; then ok "on branch main"
    else bad "on branch '$b', but the archive uses main" "git -C '$mem' branch -m '$b' main"; fi
    if probed memory git_reachable "$mrem"; then
      ok "memory remote reachable"
      if n="$(git -C "$mem" rev-list --count "origin/$b..$b" 2>/dev/null)" && [ "${n:-0}" -gt 0 ]; then
        bad "$n memory commit(s) never published" "bin/memory-sync.sh push"
      else ok "no unpublished memory commits"; fi
    else
      bad "memory remote unreachable: $mrem" "on a p2p backend this usually means this host's key is not yet in the receiver's authorized_keys"
    fi
  fi
}

# ── transcript relay ───────────────────────────────────────────────────────────────────────────
doctor_relay() {
  head_ "transcript relay ($backend)"
  case "$backend" in
    local)
      dest="${SCRUBJAY_LOCAL_CHATS:-}"
      if [ -z "$dest" ]; then bad "SCRUBJAY_LOCAL_CHATS unset" "point it at the mounted archive"
      elif [ ! -d "$dest" ]; then bad "archive path missing: $dest" "is the NAS mounted? see bin/sj-mount.sh"
      elif [ ! -w "$dest" ]; then bad "archive not writable: $dest" "check ownership/permissions on the mount"
      else ok "archive writable: $dest"; fi
      ;;
    rsync-wg)
      tgt="${SCRUBJAY_WG_TARGET:-}"
      if [ -z "$tgt" ]; then bad "SCRUBJAY_WG_TARGET unset" "bin/onboard.sh"
      else
        # The relay key is pinned to `rrsync -wo`, so ANY command we send is refused by design —
        # a non-zero exit is expected and proves nothing. What distinguishes reachable from not is
        # ssh's own 255: connection or authentication failure. Anything else means we got in and the
        # forced command did its job.
        probed relay relay_ssh "$tgt"
        if [ "$?" = 255 ]; then bad "cannot authenticate to $tgt" "add this host's relay key to the receiver's authorized_keys (a human with root on the receiver must do this)"
        else
          ok "receiver reachable and key accepted: $tgt"
          relay_write; wrc=$?
          if [ "$wrc" = 0 ]; then ok "receiver accepts uploads (create + replace)"
          else bad "key accepted, but a real upload failed (exit $wrc)" "run the rsync from hooks/transports/rsync-wg.sh by hand to see the receiver's error; a different rsync version or permissions on the receiver are the usual causes"; fi
        fi
      fi
      [ -n "${SCRUBJAY_MCP_REMOTE:-}" ] && ok "read channel configured (${SCRUBJAY_MCP_REMOTE})" \
        || note "no SCRUBJAY_MCP_REMOTE — write-only host: /sjresume and archive search cannot read back (bin/onboard-mcp-client.sh)"
      ;;
    git)
      chats="$(sj_chats 2>/dev/null || true)"
      if [ -z "$chats" ] || [ ! -d "$chats/.git" ]; then bad "no chats repo at ${chats:-<unset>}" "bin/sj-bootstrap.sh"
      elif r="$(git -C "$chats" remote get-url origin 2>/dev/null)" && probed relay git_reachable "$r"; then ok "chats remote reachable"
      else bad "chats remote unreachable" "check the SSH key for GitHub"; fi
      ;;
    off) note "relay disabled — transcripts stay on this machine" ;;
  esac
}

# ── harnesses ──────────────────────────────────────────────────────────────────────────────────
# The hc keeper (bin/keepers/hc.sh): hc itself, the version scrubjay was tested with, a core whose
# environment no agent left its session in (every terminal takes the core's), and how to detach.
doctor_hc() {
  local keep="$1" v t pid dirty key cfg="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-core/config.toml"
  sj_load_keeper 2>/dev/null; t="$(sjk_hc_tested)"
  if ! sj_has "${SJ_HC_BIN:-hc}"; then
    bad "keep: SCRUBJAY_KEEPER=hc but hc is not installed, so agents are kept nowhere" \
      "install herdr-core from releases.herdr.dev (read its install script first), or set SCRUBJAY_KEEPER=tmux"
    return 0
  fi
  v="$(sj_hc --version 2>/dev/null | awk '{print $2; exit}')"
  ok "keep: SCRUBJAY_KEEP=$keep, agents run in herdr-core terminals (hc ${v:-?})"
  [ "$v" = "$t" ] || note "hc: ${v:-unknown version}, but scrubjay is tested with $t — hc is 0.1.x and its Linux builds are unsigned, so change versions on purpose"
  pid="$(sj_hc server status --json 2>/dev/null | jq -r '.pid // empty' 2>/dev/null)"
  if [ -z "$pid" ]; then
    note "hc: no core runs now; the next sj launch starts one"
  elif [ -r "/proc/$pid/environ" ]; then
    dirty="$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^\(CLAUDECODE\|CLAUDE_CODE_SESSION_ID\|CLAUDE_CODE_CHILD_SESSION\|CLAUDE_PID\)=.*/\1/p' | paste -sd ' ' -)"
    if [ -n "$dirty" ]; then
      bad "hc: the core (pid $pid) was started from inside an agent ($dirty): every terminal it starts inherits that, and Claude stops saving transcripts" \
        "from a terminal outside hc and outside any agent: hc server restart --fresh   (running agents stay)"
    else
      ok "hc: the core (pid $pid) carries no agent's session"
    fi
  fi
  key="$(sed -n 's/^[[:space:]]*detach_key[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$cfg" 2>/dev/null | head -n 1)"
  if [ -n "$key" ]; then ok "hc: detach with $key"
  else note "hc: detach with ctrl+\\ (the default) — where \\ needs AltGr, set detach_key = \"ctrl+q\" in $(sj_pretty_path "$cfg")"; fi
}

doctor_harnesses() {
  head_ "harnesses"
  for h in $(sj_harnesses); do
    if [ ! -f "$APP/bin/adapters/$h.sh" ]; then bad "no adapter for '$h'" "known: $(sj_known_harnesses 2>/dev/null | tr '\n' ' ')"; continue; fi
    if sj_adapter_call "$h" sjh_present >/dev/null 2>&1; then
      cfg="$(sj_adapter_call "$h" sjh_config_dir 2>/dev/null)"
      [ -d "$cfg" ] && ok "$h: installed, config at $(sj_pretty_path "$cfg")" \
                    || note "$h: installed, but no config dir yet (bin/sync-config.sh)"
    else
      note "$h: configured to sync, but not installed on this machine"
    fi
  done
  # Optional, so a note rather than a failure: `claude resume <sid>` from a plain terminal.
  case " $(sj_harnesses) " in
    *" claude "*)
      if bash "$APP/bin/sj-shell-install.sh" --status >/dev/null 2>&1; then
        ok "shell integration: 'claude resume <sid>' works from a terminal"
      else
        note "shell integration not in your rc — for 'claude resume <sid>' from any machine: bash $(sj_pretty_path "$APP")/bin/sj-shell-install.sh"
      fi ;;
  esac
  # Keeping agents alive past the terminal (bin/sj-keep.sh): a setting, and tmux to do it with.
  local keep="${SCRUBJAY_KEEP:-off}" tmux_bin="${SJ_KEEP_TMUX:-tmux}"
  case "$keep" in
    off|'') note "agents end with the terminal that started them — to keep them over SSH, set SCRUBJAY_KEEP=ssh (needs tmux)" ;;
    ssh|always)
      if [ "$(sj_keeper)" = hc ]; then doctor_hc "$keep"
      elif sj_has "$tmux_bin"; then ok "keep: SCRUBJAY_KEEP=$keep, agents run inside tmux ($("$tmux_bin" -V 2>/dev/null))"
      else bad "keep: SCRUBJAY_KEEP=$keep but tmux is not installed, so agents still end with the terminal" "$(sj_install_hint tmux)"; fi ;;
    *) bad "keep: SCRUBJAY_KEEP='$keep' is not off, ssh or always" "set SCRUBJAY_KEEP=ssh in ~/.config/scrubjay/config" ;;
  esac
  # Stray kept agents (bin/sj-reap.sh): only matters while agents are kept.
  if [ "$keep" = ssh ] || [ "$keep" = always ]; then
    case "${SCRUBJAY_REAP:-on}" in
      off)  note "reap: SCRUBJAY_REAP=off, so kept agents nobody returns to hold their memory until stopped by hand" ;;
      on|warn)
        if "${SJ_REAP_CRONTAB:-crontab}" -l 2>/dev/null | grep -qF "scrubjay sj-reap"; then
          ok "reap: SCRUBJAY_REAP=${SCRUBJAY_REAP:-on}, stray kept agents checked every 15 min (sj-reap.sh ls)"
        else
          bad "reap: SCRUBJAY_REAP=${SCRUBJAY_REAP:-on} but nothing runs it" "bash $(sj_pretty_path "$APP")/bin/sj-reap.sh install"
        fi ;;
      *) bad "reap: SCRUBJAY_REAP='$SCRUBJAY_REAP' is not on, warn or off" "set SCRUBJAY_REAP=on in ~/.config/scrubjay/config" ;;
    esac
  fi
  # A bell when an agent finishes a turn or asks for a permission (bin/sj-notify.sh).
  case "${SCRUBJAY_NOTIFY:-off}" in
    on)
      ok "notify: a bell when an agent finishes a turn or asks for a permission"
      # Run from inside nvim's :terminal: its default 'belloff' swallows the bell.
      if [ -n "${NVIM:-}" ] && sj_has nvim; then
        case ",$(sj_timeout 3 nvim --server "$NVIM" --remote-expr '&belloff' 2>/dev/null)," in
          *,all,*|*,term,*) note "notify: this nvim's 'belloff' swallows the bell — set it without \"term\" (docs: day-to-day, Notifications)" ;;
        esac
      fi ;;
    off) note "notify: off — for a bell when an agent finishes a turn: set SCRUBJAY_NOTIFY=on in ~/.config/scrubjay/config" ;;
    *)   bad "SCRUBJAY_NOTIFY='$SCRUBJAY_NOTIFY' is not on or off" "set SCRUBJAY_NOTIFY=on or off in ~/.config/scrubjay/config" ;;
  esac
  # Quiet hours: no bell and no push in the window (bin/sj-notify.sh).
  if [ -n "${SCRUBJAY_QUIET_HOURS:-}" ]; then
    local q="$SCRUBJAY_QUIET_HOURS"
    if [[ "$q" == *-* ]] && sj_quiet_minutes "${q%%-*}" >/dev/null && sj_quiet_minutes "${q#*-}" >/dev/null; then
      ok "quiet hours: no bell and no push from ${q%%-*} to ${q#*-}"
    else
      bad "quiet hours: SCRUBJAY_QUIET_HOURS='$q' is not a window like 22:00-07:00, so it is ignored" "set e.g. SCRUBJAY_QUIET_HOURS=22:00-07:00 in ~/.config/scrubjay/config"
    fi
  fi
  doctor_push
}

# A push to the phone when an agent waits and nobody is attached (bin/sj-notify.sh, ntfy). The topic
# is a capability, so it is never shown: only that it is set, and how long it is.
doctor_push() {
  local url="${SCRUBJAY_NTFY_URL:-}" topic="${SCRUBJAY_NTFY_TOPIC:-}" mode shown last
  if [ -z "$url" ] && [ -z "$topic" ]; then
    case "${SCRUBJAY_PUSH:-}" in
      detached|always) bad "push: SCRUBJAY_PUSH=$SCRUBJAY_PUSH but no server" "set SCRUBJAY_NTFY_URL and SCRUBJAY_NTFY_TOPIC in ~/.config/scrubjay/config" ;;
      *) note "push: off — for a phone push when an agent waits and nobody is attached: bash $(sj_pretty_path "$APP")/bin/sj-notify.sh setup <ntfy-url> (docs: day-to-day, Push to your phone)" ;;
    esac
    return 0
  fi
  if [ -z "$url" ] || [ -z "$topic" ]; then
    bad "push: SCRUBJAY_NTFY_URL and SCRUBJAY_NTFY_TOPIC go together, and $([ -z "$url" ] && echo SCRUBJAY_NTFY_URL || echo SCRUBJAY_NTFY_TOPIC) is not set" \
        "set both in ~/.config/scrubjay/config"
    return 0
  fi
  mode="${SCRUBJAY_PUSH:-detached}"
  case "$mode" in
    off) note "push: SCRUBJAY_PUSH=off, so nothing is pushed although a server is set"; return 0 ;;
    detached|always) ;;
    *) bad "push: SCRUBJAY_PUSH='$mode' is not off, detached or always" "set SCRUBJAY_PUSH=detached in ~/.config/scrubjay/config"; return 0 ;;
  esac
  shown="$(printf '%s' "${url%/}" | sed -E 's#(//)[^/@]*@#\1***@#')"
  shown="$shown, topic hidden (${#topic} chars)${SCRUBJAY_NTFY_TOKEN:+, with a token}"
  if [ "$PUSH_TEST" = 1 ]; then
    if bash "$APP/bin/sj-notify.sh" test-push >/dev/null 2>&1; then
      ok "push: $mode, to $shown — a test push went out; check the phone"
    else
      bad "push: $mode, to $shown — the server did not take a test push" "check the URL, topic and token; bash $(sj_pretty_path "$APP")/bin/sj-notify.sh test-push"
    fi
  elif probed push bash "$APP/bin/sj-notify.sh" health; then
    ok "push: $mode, to $shown — the server answers (a test push: sj-doctor.sh --push harnesses)"
  else
    bad "push: $mode, to $shown — the server does not answer its health check" "is ntfy running, and reachable from here? then: bash $(sj_pretty_path "$APP")/bin/sj-notify.sh test-push"
  fi
  last="$(cat "$(sj_progress_dir)/notify/last" 2>/dev/null)"
  case "$last" in
    *" fail "*) note "push: the last push ($(echo "$last" | cut -d' ' -f3), $(sj_epoch_stamp "${last%% *}")) did not reach the server" ;;
  esac
  # What a tap on the push opens (bin/sj-notify.sh): the Claude app for a Remote Control session, else
  # the SSH app.
  local tap=""
  [ "${SCRUBJAY_CLAUDE_RC:-off}" = on ] && tap="kept Claude sessions in the Claude app (Remote Control)"
  if [ -n "${SCRUBJAY_PUSH_SSH_URL:-}" ]; then tap="${tap:+$tap, }this host in your SSH app"; fi
  if [ -n "$tap" ]; then note "push: a tap opens $tap"
  else note "push: a tap opens only the ntfy app — for your SSH app: SCRUBJAY_PUSH_SSH_URL=ssh://user@host:22 in ~/.config/scrubjay/config"; fi
  return 0
}

# ── last recorded outcomes ─────────────────────────────────────────────────────────────────────
# ── stranded sessions ──────────────────────────────────────────────────────────────────────────
# Every other section asks whether the wiring is sound. This one asks whether anything fell through
# it: a session that ended without the session-end hook firing (kill -9, closed terminal, power cut)
# is catalogued by nothing and — because the relay breadcrumb is written by the ship that never ran
# — reported by nothing either. `--dry-run` counts without writing, shipping or pushing, which is
# what keeps this section inside sj-doctor's read-only contract.
doctor_sessions() {
  head_ "sessions"
  local out n
  # The DEFAULT window, not --all: this reports the set the next SessionStart will actually fix,
  # which is what makes the advice below true. A pre-scrubjay back catalogue is not a fault, and
  # counting it here would turn a healthy machine into a wall of findings.
  out="$("$APP/bin/sj-reconcile.sh" --dry-run 2>/dev/null)" || out=""
  if [ -z "$out" ]; then
    note "could not enumerate sessions for this harness"
    return 0
  fi
  n="$(printf '%s' "$out" | sed -n 's/^sj-reconcile: \([0-9][0-9]*\) session.*/\1/p')"
  if [ -z "$n" ] || [ "$n" = 0 ]; then
    ok "every session on this disk is in the catalogue"
  else
    # Not a FAIL: the content is safe on disk and the fix is one command. It is a finding, not a
    # broken machine — and the next SessionStart will clear it on its own.
    note "$n session(s) on this disk are not in the catalogue (they ended without a clean exit)"
    printf '%s\n' "$out" | sed -n '2,6p' | sed 's/^/    /'
    note "the next session reconciles them automatically; or now: bin/sj-reconcile.sh --all"
  fi
}

doctor_jobs() {
  head_ "jobs"
  local here n s r st age units any=0 sc="${SJ_JOB_SYSTEMCTL:-systemctl}" tmp
  tmp="$(mktemp)" || return 0   # the spec's errors, apart from the JSON a good one prints
  here="$(sj_host)"; units="${SJ_JOB_UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
  for f in "$(sj_jobs_dir 2>/dev/null)"/*.toml; do
    [ -f "$f" ] || continue
    n="$(basename "$f" .toml)"
    if ! s="$(sj_job_get "$n" 2>"$tmp")"; then bad "job $n: the spec does not read: $(head -n 1 "$tmp")" "fix $(sj_pretty_path "$f")"; continue; fi
    [ "$(printf '%s' "$s" | jq -r .host)" = "$here" ] || continue
    any=1
    if [ "$(printf '%s' "$s" | jq -r .enabled)" != true ]; then note "job $n: disabled in its spec"; continue; fi
    if [ -z "$(printf '%s' "$s" | jq -r .when)" ]; then note "job $n: no schedule, run by hand (sj job run $n)"
    elif [ ! -f "$units/scrubjay-job-$n.timer" ]; then bad "job $n: no timer installed" "sj job install"; continue
    elif sj_has "$sc" && ! "$sc" --user is-enabled "scrubjay-job-$n.timer" >/dev/null 2>&1; then
      bad "job $n: its timer is not enabled" "sj job enable $n"
    else ok "job $n: timer installed ($(printf '%s' "$s" | jq -r .when))"; fi
    r=""; for x in "$(sj_runs_dir)/$n"/*.run; do [ -f "$x" ] && r="$x"; done
    if [ -z "$r" ]; then note "job $n: no run yet"
    else
      st="$(jq -r '"\(.status) \(.start)\(if .reason != "" then " · " + .reason else "" end)"' "$r" 2>/dev/null)"
      # A failed run is a ✗ for a day: the next run either clears it or fails anew.
      age=$(( $(date +%s) - $(sj_mtime "$r" || date +%s) ))
      case "$st" in
        ok*|skipped*) ok "job $n: last run $st" ;;
        escalated*) note "job $n: waits for you: ${st#escalated }" ;;
        *) if [ "$age" -lt 86400 ]; then bad "job $n: last run $st" "sj job log $n"
           else note "job $n: last run $st (over a day ago, no longer counted)"; fi ;;
      esac
    fi
  done
  rm -f "$tmp"
  if [ "$any" = 0 ]; then note "no jobs run on $here"; return 0; fi
  # Where a person reads how runs went: the archive's copy, else this machine's.
  local jl on=""; jl="$(sj_pretty_path "$(sj_runs_dir)/jobs.log")"
  case "$backend" in
    local)    [ -n "${SCRUBJAY_LOCAL_CHATS:-}" ] && jl="$(sj_pretty_path "$SCRUBJAY_LOCAL_CHATS/$here/jobs/jobs.log")" ;;
    rsync-wg) [ -n "${SCRUBJAY_WG_TARGET:-}" ] && jl="${SCRUBJAY_WG_TARGET%/}/$here/jobs/jobs.log" on=" (on the receiver)" ;;
  esac
  note "job log: $jl$on — a line per run, each run's output beside its record (<job>/<run>.log), kept ${SCRUBJAY_JOB_KEEP_DAYS:-30} days"
  if sj_has loginctl && [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
    bad "linger is off: timers do not fire after a reboot until you log in" "sudo loginctl enable-linger $(id -un)"
  fi
}

doctor_outcomes() {
  # The checks above prove the wiring; these say what actually happened last time.
  head_ "last recorded outcomes"
  for pair in "ship:$(sj_ship_status_file)" "memory:$(sj_memory_status_file)"; do
    what="${pair%%:*}"; f="${pair#*:}"
    # No '^' anchor: the memory breadcrumb keeps one line per mode, so a pull failure must still
    # be seen after a push that had nothing to publish (which records `skip`, not `ok`).
    if [ ! -s "$f" ]; then note "$what: nothing recorded yet"
    elif grep -q 'result=fail' "$f" 2>/dev/null; then
      bad "$what: last attempt FAILED — $(grep 'result=fail' "$f" | tr '\n' ';')" "re-run it and re-check"
    elif grep -q 'result=skip' "$f" 2>/dev/null && ! grep -q 'result=ok' "$f" 2>/dev/null; then
      note "$what: nothing to publish yet — no run has actually reached the remote"
    else ok "$what: last attempt ok"; fi
  done
}

# ── start the network probes ───────────────────────────────────────────────────────────────────
# Same preconditions as the sections that read them, so nothing is probed that goes unreported.
for s in $WANT; do
  case "$s" in
    data)
      d="$(sj_data 2>/dev/null || true)"
      [ -n "$d" ] && [ -d "$d/.git" ] && r="$(git -C "$d" remote get-url origin 2>/dev/null)" \
        && [ -n "$r" ] && probe data git_reachable "$r" ;;
    memory)
      r="$(sj_memory_remote)"
      [ -n "$r" ] && [ -d "$(sj_memory)/.git" ] && probe memory git_reachable "$r" ;;
    relay)
      case "$backend" in
        rsync-wg) [ -n "${SCRUBJAY_WG_TARGET:-}" ] && probe relay relay_ssh "$SCRUBJAY_WG_TARGET" ;;
        git) d="$(sj_chats 2>/dev/null || true)"
             [ -n "$d" ] && [ -d "$d/.git" ] && r="$(git -C "$d" remote get-url origin 2>/dev/null)" \
               && probe relay git_reachable "$r" ;;
      esac ;;
    harnesses)
      [ -n "${SCRUBJAY_NTFY_URL:-}" ] && [ -n "${SCRUBJAY_NTFY_TOPIC:-}" ] && [ "$PUSH_TEST" = 0 ] &&
        case "${SCRUBJAY_PUSH:-detached}" in detached|always) probe push bash "$APP/bin/sj-notify.sh" health ;; esac ;;
  esac
done

# ── run what was asked for ─────────────────────────────────────────────────────────────────────
for s in $WANT; do "doctor_$s"; done

# ── verdict ────────────────────────────────────────────────────────────────────────────────────
# When only some sections ran, say so in the verdict. "healthy" has to mean "everything checked
# passed", never "everything passed" — otherwise a narrow run reads as a whole-machine all-clear.
scope=""; [ "$WANT" = "$SECTIONS" ] || scope=" (checked: $WANT)"
printf '\n'
if [ "$_fail" -eq 0 ]; then
  printf '\033[32m✓ healthy\033[0m%s — %d checks passed, %d informational\n' "$scope" "$_pass" "$_note"
else
  printf '\033[31m✗ %d problem(s)\033[0m%s — %d checks passed, %d informational\n' "$_fail" "$scope" "$_pass" "$_note"
fi
[ "$_fail" -eq 0 ]
