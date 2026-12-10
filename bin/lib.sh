#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Shared helpers for the scrubjay app. Source this; do not execute.
# The app (logic) is this repo; personal content lives in a separate data repo, and
# transcripts in a separate relay repo. Pointers come from ~/.config/scrubjay/config.

sj_load_config() {
  [ -f "$HOME/.config/scrubjay/config" ] && . "$HOME/.config/scrubjay/config"
  : "${SCRUBJAY_TRANSCRIPT_BACKEND:=git}"
}

# ---- portability: GNU coreutils vs BSD/macOS ---------------------------------------------------
# scrubjay grew up on Linux, so GNU flags leaked in. Most of them fail *quietly* off GNU — a
# `2>/dev/null || echo 0` fallback turns "this tool doesn't exist here" into a plausible-looking
# wrong answer. These shims keep every call site honest on both userlands. Anything added below
# must degrade loudly or fail closed, never to a made-up value.

sj_has() { command -v "$1" >/dev/null 2>&1; }

# The command that installs a distro package here, for a message — never run by scrubjay: package
# installs need root, and root is the user's to use. `sj_install_hint tmux` → "sudo apt install tmux".
sj_install_hint() {
  local pkg="$1"
  if   sj_has brew;    then printf 'brew install %s' "$pkg"
  elif sj_has apt-get; then printf 'sudo apt install %s' "$pkg"
  elif sj_has dnf;     then printf 'sudo dnf install %s' "$pkg"
  elif sj_has pacman;  then printf 'sudo pacman -S %s' "$pkg"
  elif sj_has zypper;  then printf 'sudo zypper install %s' "$pkg"
  elif sj_has apk;     then printf 'sudo apk add %s' "$pkg"
  else printf "install '%s' with this system's package manager" "$pkg"; fi
}

# Canonical absolute path, existing paths only (GNU `realpath -e` semantics), with every symlink
# component resolved.
#
# SECURITY: two callers (sj_archive_copy below, confine() in bin/sjmcp-serve.sh) use this to prove
# an archive entry does not escape its root, and the archive is written by *other* hosts over the
# relay — so a symlink can sit inside it that never appears in the path we were handed. A shim that
# only resolved the parent directory would be a confinement bypass. If nothing here can do full
# resolution we return non-zero and let the caller refuse; we never guess.
sj_realpath() {  # sj_realpath <path>
  local p="$1" r
  [ -e "$p" ] || return 1
  # GNU realpath. BSD/macOS realpath has no -e but fails on a missing path anyway, so try both.
  if sj_has realpath; then
    r="$(realpath -e "$p" 2>/dev/null)" || r="$(realpath "$p" 2>/dev/null)" || r=""
    [ -n "$r" ] && { printf '%s' "$r"; return 0; }
  fi
  # readlink -f: GNU everywhere, macOS only since Ventura. Absent on older BSDs.
  if r="$(readlink -f "$p" 2>/dev/null)" && [ -n "$r" ]; then printf '%s' "$r"; return 0; fi
  if sj_has python3; then
    r="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$p" 2>/dev/null)" \
      && [ -n "$r" ] && { printf '%s' "$r"; return 0; }
  fi
  return 1
}

# Epoch mtime / size in bytes of a file. GNU stat is -c, BSD stat is -f. Both return non-zero
# rather than a fabricated 0, so callers can tell "empty file" from "couldn't ask".
sj_mtime() { stat -c%Y "$1" 2>/dev/null || stat -f%m "$1" 2>/dev/null; }
sj_size()  { stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null; }

# Epoch seconds -> YYYY-MM-DD. GNU takes -d @N, BSD takes -r N.
sj_epoch_ymd() {  # sj_epoch_ymd <epoch>
  date -d "@$1" +%Y-%m-%d 2>/dev/null || date -r "$1" +%Y-%m-%d 2>/dev/null
}

# Epoch seconds -> "YYYY-MM-DD HH:MM" in LOCAL time — the catalogue row's timestamp format.
# Local, not UTC, because a row written live uses a bare `date`, and a catalogue whose rows are
# in two different timezones sorts wrong. That is also why a reconciled row dates itself from the
# transcript's mtime rather than the ISO-8601 timestamps *inside* it: those are UTC, and shifting
# them to local needs `date -d` (GNU) or `date -j -f` (BSD) — the exact split these shims exist to
# avoid. mtime is already local-clock-comparable, needs no jq pass, and for a session that died
# without warning it is precisely the fact we want: when it last wrote anything.
sj_epoch_stamp() {  # sj_epoch_stamp <epoch>
  date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null
}

# In-place sed. GNU treats -i's argument as optional; BSD requires an explicit backup suffix, so
# `sed -i -e …` on macOS silently eats "-e" as the suffix. Passing '' explicitly is the only form
# both accept — via two different argument shapes.
sj_sed_i() {  # sj_sed_i <sed-args…> <file>
  if sed --version >/dev/null 2>&1; then sed -i "$@"; else sed -i '' "$@"; fi
}

# `timeout <secs> <cmd…>`, degrading to an unguarded run. GNU coreutils only: macOS has it as
# `gtimeout` if coreutils is installed, and otherwise not at all — where the bare call would fail
# with "command not found" and the git push it guards would simply never happen. Losing the timeout
# is a far smaller harm than losing the command, so the last resort runs it unguarded.
sj_timeout() {  # sj_timeout <secs> <cmd> [args…]
  local secs="$1"; shift
  if   sj_has timeout;  then timeout  "$secs" "$@"
  elif sj_has gtimeout; then gtimeout "$secs" "$@"
  else "$@"; fi
}

# Files under <dir> matching <name-glob>, newest first, one path per line. Replaces
# `find -printf '%T@ %p\n' | sort -rn` — -printf is a GNU extension that BSD find lacks entirely.
sj_ls_by_mtime() {  # sj_ls_by_mtime <dir> <name-glob> [maxdepth]
  local dir="$1" glob="$2" depth="${3:-}" f
  [ -d "$dir" ] || return 0
  { if [ -n "$depth" ]; then find "$dir" -maxdepth "$depth" -type f -name "$glob" 2>/dev/null
    else                     find "$dir" -type f -name "$glob" 2>/dev/null; fi
  } | while IFS= read -r f; do printf '%s\t%s\n' "$(sj_mtime "$f")" "$f"; done \
    | sort -rn | cut -f2-
}

# Absolute path of the app repo (this file lives in <app>/bin/).
sj_app() { (cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd); }

# Display-only: collapse a leading $HOME back to ~ so status/prompt output printed to the
# terminal (and anything copied from it — scrollback, screenshots, pasted bug reports) doesn't
# carry the OS username. Never use the result for anything but printing — it is not a real path.
# NOTE: the replacement side of ${../../..} is itself subject to tilde expansion, so a bare ~
# here would re-expand right back to $HOME — it must stay escaped.
sj_pretty_path() { printf '%s' "${1/#$HOME/\~}"; }

# Version of the app. VERSION is the release marker; on the supported install (a git clone) the
# precise commit is appended, so a bug report pins the exact code that ran.
sj_version() {
  local app v
  app="$(sj_app)"
  v="$(cat "$app/VERSION" 2>/dev/null)" || v=""
  [ -n "$v" ] || v="unknown"
  if sj_is_clone; then
    printf '%s (%s)' "$v" "$(git -C "$app" describe --tags --always --dirty 2>/dev/null || echo 'no tag')"
  else
    printf '%s (not a git clone — self-update disabled)' "$v"
  fi
}

# The app updates ITSELF via `git pull` in hooks/sync-session.sh, and bin/onboard.sh reads the
# clone to bootstrap. A source tarball/zip has no .git, so the pull silently no-ops and the install
# rots unnoticed. Callers use this to say so out loud rather than fail quietly.
sj_is_clone() { [ -d "$(sj_app)/.git" ] && command -v git >/dev/null 2>&1; }

# Stable host name — NOT `hostname -s` (transient on HPC login nodes).
sj_host() {
  if   [ -n "${CLAUDE_HOST:-}" ];             then printf '%s' "$CLAUDE_HOST"
  elif [ -f "$HOME/.config/scrubjay/host" ]; then cat "$HOME/.config/scrubjay/host"
  else                                             hostname -s; fi
}

# Path to the data repo (required).
sj_data() {
  sj_load_config
  if [ -z "${SCRUBJAY_DATA:-}" ]; then
    echo "scrubjay: SCRUBJAY_DATA not set — see ~/.config/scrubjay/config" >&2
    return 1
  fi
  printf '%s' "$SCRUBJAY_DATA"
}

# Path to the transcripts relay repo (optional; empty if transcript sync is off).
sj_chats() { sj_load_config; printf '%s' "${SCRUBJAY_CHATS:-}"; }

# Cross-machine memory rides its OWN git repo, self-hosted on the NAS over WireGuard — so the
# sensitive paths in auto-memory sync between machines (merge + history) without ever touching a
# third party like GitHub (which still holds only the non-sensitive config).
#   sj_memory         local working clone (Claude's per-project memory dirs symlink into it)
#   sj_memory_remote  the bare repo: a local path on the NAS box, ssh://…over-WG on clients.
#                     Empty -> memory git sync is OFF (the dir is then just machine-local).
sj_memory()        { sj_load_config; printf '%s' "${SCRUBJAY_MEMORY:-$HOME/.scrubjay/scrubjay-memory}"; }
sj_memory_remote() { sj_load_config; printf '%s' "${SCRUBJAY_MEMORY_REMOTE:-}"; }

# --- the harness seam (bin/adapters/<harness>.sh) ---------------------------------------------
# scrubjay's other pluggable half. The transport answers "where do a session's records go?"; an
# adapter answers "which coding agent produced them, and where does IT keep config, transcripts and
# resumable sessions?". Everything between the two — the archive layout, the logs catalogue, the
# memory repo, the readable layer, the sjmcp server — is harness-agnostic. See bin/adapters/README.md.
#
#   sj_harnesses   every harness this machine syncs config into (bin/sync-config.sh walks these)
#   sj_harness     the ONE harness a given hook invocation belongs to — set by whatever fired it
sj_harnesses() { sj_load_config; printf '%s' "${SCRUBJAY_HARNESSES:-claude}"; }
sj_harness()   { sj_load_config; printf '%s' "${SCRUBJAY_HARNESS:-claude}"; }

# Source one adapter into the caller's shell. The sjh_* functions share a namespace, so a caller
# that walks SEVERAL harnesses must do each in a subshell.
sj_load_adapter() {  # sj_load_adapter [harness]
  local h="${1:-}" f
  [ -n "$h" ] || h="$(sj_harness)"
  f="$(sj_app)/bin/adapters/$h.sh"
  [ -f "$f" ] || { echo "scrubjay: unknown harness '$h' (no $f)" >&2; return 1; }
  # shellcheck source=/dev/null  # harness chosen at runtime; see bin/adapters/<harness>.sh
  . "$f"
}

# Every adapter that EXISTS (not just the ones this machine syncs): an archived session can come
# from a harness this host has never run.
sj_known_harnesses() {
  local f
  for f in "$(sj_app)"/bin/adapters/*.sh; do
    [ -f "$f" ] && basename "$f" .sh
  done
}

# Call one adapter's function while a DIFFERENT adapter is loaded in the caller's shell. The sjh_*
# namespace is shared, so the only safe way to touch two harnesses at once — which a cross-harness
# hand-off must — is a subshell per call.
sj_adapter_call() {  # sj_adapter_call <harness> <sjh_fn> [args...]
  local h="$1"; shift
  ( sj_load_adapter "$h" >/dev/null 2>&1 || exit 1; "$@" )
}

# Which harness PRODUCED this session file? The archive is deliberately harness-neutral — one
# <host>/<slug>/<sid>.<ext> layout for every agent — so a session carries no label, and a hand-off
# has to work it out from the records themselves. Each adapter recognizes its own format
# (sjh_detect), which also means the whole existing back-catalogue is covered without a migration.
# Prints the harness name; fails (1) if nothing claims the file.
sj_detect_harness() {  # sj_detect_harness <transcript>
  local f="$1" h
  [ -s "$f" ] || return 1
  for h in $(sj_known_harnesses); do
    if sj_adapter_call "$h" sjh_detect "$f" 2>/dev/null; then printf '%s' "$h"; return 0; fi
  done
  return 1
}

# The session's first real user prompt, as one line of plain text ("" if there isn't one).
# Reads the Claude Code / JSONL record shape; a harness that stores sessions differently supplies
# its own extractor as sjh_session_topic (bin/adapters/<harness>.sh).
#
# This is the ONLY topic an ordinary session ever gets: SessionEnd fires with no model in the loop,
# so the model-authored essence exists only on the /sjlog path. Everything it fails to read lands
# in the catalogue as `(no text)`. So it is worth being careful about three things.
#
# 1. `.message.content` is a string on some records and an ARRAY of content blocks on others —
#    which is the common shape for a typed prompt. Reading only the string form silently drops
#    most sessions, so normalize the array to its joined text blocks first (tool_result / image
#    blocks carry no prompt and are skipped).
#
# 2. `isMeta` is Claude Code's own marker for a record the user did not type: the `Caveat:`
#    preamble, hook output, a skill's injected header, and — the one that mattered most — the
#    expanded *body* of a slash command, which arrives as a user record immediately after the
#    invocation. Reading that body made `/sjrecall foo` log its own command markdown ("The user
#    wants to find a past conversation…") as the session's topic: a WRONG topic, which is worse
#    than a blank one because nothing about it looks broken. Keying on the flag is exact where
#    guessing from adjacency was not. `isSidechain` marks a subagent's turns — never the session's
#    own topic. Both are read defensively (`!= true`), so a record lacking the field still counts.
#
# 3. The injected `<...>` wrappers are *stripped* rather than used to reject the whole record.
#    A typed prompt routinely arrives with a `<system-reminder>` block glued to it, and rejecting
#    on a leading `<` threw the prompt away with the wrapper. Anything still opening with `<` after
#    the strip is an injected block we don't know, and is skipped as before.
#
# When there is no prose at all the topic falls back to the slash command the user actually ran
# (`/clear`, `/sjresume 065f6e66`). That is what most topic-less sessions in the catalogue turn out
# to be, and naming the command is honest: it says the session happened and what it was.
# Prose wins over the command, so a session that runs `/clear` and then does real work is still
# titled by the work.
#
# Mode `prompts` emits every prose prompt as a JSON array instead — the input to sj_ai_topic.
sj_session_topic() {  # sj_session_topic <transcript.jsonl> [prompts]
  jq -rs --arg mode "${2:-}" '
    def clean:
        gsub("(?s)<local-command-caveat>.*?</local-command-caveat>"; "")
      | gsub("(?s)<system-reminder>.*?</system-reminder>"; "")
      | gsub("(?s)<environment_context>.*?</environment_context>"; "")
      | gsub("(?s)<user-prompt-submit-hook>.*?</user-prompt-submit-hook>"; "")
      | sub("^\\s+"; "") | sub("\\s+$"; "");
    def trim: sub("^\\s+"; "") | sub("\\s+$"; "");
    def cmd:
      if test("<command-name>") then
        ((capture("<command-name>(?<v>[^<]*)</command-name>").v | trim) as $n
         | (if test("<command-args>")
            then (capture("(?s)<command-args>(?<v>.*?)</command-args>").v | trim) else "" end) as $a
         | if $n == "" then "" elif $a == "" then $n else $n + " " + $a end)
      else "" end;
    [ .[]
      | select(.type == "user" and .isSidechain != true and .isMeta != true)
      | .message.content
      | if type == "array" then [ .[] | select(.type == "text") | .text ] | join("\n") else . end
      | select(type == "string") ]
    | ( [ .[] | select(test("<command-name>") | not) | clean
          | select(. != ""
                   and ((startswith("<") or startswith("Caveat")
                         or startswith("[Request interrupted")) | not)) ] ) as $prose
    | ( [ .[] | cmd | select(. != "") ] | first ) as $cmd
    | if $mode == "prompts" then $prose | tojson else $prose[0] // $cmd // "" end' \
    "$1" 2>/dev/null | tr '\n\t' '  ' | sed 's/  */ /g; s/^ *//; s/ *$//'
}

# The date a session STARTED, as YYYY-MM-DD, read from the transcript's own records.
#
# This is what the readable filename is dated by, and it must be a pure function of the session:
# the readable file is (re)written on EVERY publish — /sjlog can run several times, then session end
# runs — and each publish recomputes the name. A name derived from anything mutable produces a
# second file instead of overwriting the first, and since nothing prunes the readable tree (the
# rrsync receiver's key is write-only by design) the older, shorter copy survives as a duplicate of
# the same session. The readers then disagree: /sjrecall scores both and can rank the stale one
# higher, and resolve_ref returns whichever it iterates onto first.
#
# File mtime was that mutable thing, in two ways. A session /sjlog'd either side of midnight
# changed dates mid-life; and a transcript's mtime does not survive being copied — the `local`
# transport ships with `cp -f` (no -p), so bin/backfill-readable.sh, reading the archived copy,
# would date a session from when it was *shipped* and mint a second name for it.
#
# Reading only the head keeps this cheap on a transcript that can be tens of MB, and each line is
# parsed on its own (`-R … fromjson?`) so one odd or truncated line is skipped rather than failing
# the read. Falls back to mtime, then to today: a date is always produced, never an empty path
# component.
sj_transcript_date() {  # sj_transcript_date <transcript>
  local src="$1" t="" d mt
  if command -v jq >/dev/null 2>&1; then
    # Claude and codex are JSONL and carry an ISO-8601 `timestamp` per record — but not necessarily
    # on the FIRST line (Claude opens with a `mode`/`sessionId` record), hence the small window.
    # Bounded in BYTES as well as lines: opencode's export is one enormous single line, and a
    # line-count limit alone would pull the whole document through jq only to find no `.timestamp`.
    # A truncated tail just fails `fromjson?`, which this already tolerates.
    t="$(head -c 262144 "$src" 2>/dev/null | head -100 \
          | jq -rR 'fromjson? | .timestamp? // empty' 2>/dev/null | head -1)"
    # opencode's export is a single JSON *document*, so the line-wise read above finds nothing. Its
    # start time is one field — in epoch MILLISECONDS. This matters most for opencode: its transcript
    # is exported fresh into a temp file on every publish, so its mtime is always "now".
    [ -n "$t" ] || t="$(jq -r '.info.time.created? // empty' "$src" 2>/dev/null)"
  fi
  case "$t" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*)
      # ISO-8601: slice the date off the string rather than parsing it. `date -d` is GNU-only and
      # `date -r` means different things on GNU (epoch) and BSD (file mtime) — staying in string
      # space sidesteps the split the shims at the top of this file exist for.
      printf '%.10s' "$t"; return 0 ;;
    ''|*[!0-9]*) ;;                                  # not a date and not a number — fall through
    *)
      [ "${#t}" -gt 11 ] && t="${t%???}"             # milliseconds once it outgrows 11 digits
      d="$(sj_epoch_ymd "$t")" && [ -n "$d" ] && { printf '%s' "$d"; return 0; } ;;
  esac
  mt="$(sj_mtime "$src")" && [ -n "$mt" ] && d="$(sj_epoch_ymd "$mt")" && [ -n "$d" ] \
    && { printf '%s' "$d"; return 0; }
  date +%F
}

# Free text -> a filename-safe slug: lowercase [a-z0-9-], no leading/trailing dashes, truncated to
# <maxlen> (default 40) without leaving a dangling dash. Every archived artifact's name goes through
# here, which is what lets `mcp/sjmcp_server.py` parse metadata straight off a filename: the slug can
# never contain the `__` that separates a topic from its session handle.
sj_slugify() {  # sj_slugify <text> [maxlen]
  printf '%s' "$1" | tr "[:upper:]" "[:lower:]" | tr -cs "a-z0-9" "-" \
    | sed -E "s/^-+//; s/-+$//" | cut -c1-"${2:-40}" | sed -E "s/-+$//"
}

# First free path of the form <dir>/<stem>.<ext>, adding a -2, -3, … suffix on a clash. Callers use
# it to keep same-day, same-topic artifacts from overwriting each other.
sj_unique_path() {  # sj_unique_path <dir> <stem> <ext>
  local dir="$1" stem="$2" ext="$3" n=2
  if [ ! -e "$dir/$stem.$ext" ]; then printf '%s/%s.%s' "$dir" "$stem" "$ext"; return; fi
  while [ -e "$dir/$stem-$n.$ext" ]; do n=$((n + 1)); done
  printf '%s/%s-%s.%s' "$dir" "$stem" "$n" "$ext"
}

# The key a project's cross-machine content (memory, notes) is filed under in the memory repo:
# <mem>/<project_key>/. It MUST agree with what bin/claude-sync.sh links, which is the basename of
# Claude Code's own ~/.claude/projects/<slug>/ dir — so ask the adapter, whose sjh_project_dir finds
# that dir by *reading* local transcripts rather than re-encoding the path (Claude's slug encoding
# is lossy, and a symlinked home makes the naive encoding wrong outright).
#
# The fallback matters as much as the happy path: on a host with no Claude Code at all, an opencode
# or codex session must still land in the SAME directory as a Claude session for the same cwd, or
# the two harnesses would file the same project under two names and /sjrecall would only ever see
# half of it. Slugging the resolved cwd is exactly what sjh_project_dir itself falls back to.
sj_project_key() {  # sj_project_key [cwd]
  local cwd="${1:-$PWD}" d real
  if d="$(sj_adapter_call claude sjh_project_dir "$cwd" 2>/dev/null)" && [ -n "$d" ]; then
    basename "$d"; return
  fi
  real="$(sj_realpath "$cwd" || printf '%s' "$cwd")"
  printf '%s' "$real" | sed 's/[^A-Za-z0-9-]/-/g'
}

# The directory a session is FILED under: where it started, as its own records say — not where it
# happens to be when a hook fires. A harness's hook payload carries the *live* cwd, and a session
# that `cd`s into a subdirectory (or is exited and resumed there) would otherwise be filed under a
# second project the next time it is published: a second readable copy under the same `__<sid8>`
# handle, plus a catalogue row and a CLAUDE.local.md from the wrong project. The origin is also what
# the raw transcript's slug, sj-reconcile.sh and backfill-readable.sh already go by, so every path
# agrees. The given cwd is only the fallback, for a transcript that records none.
sj_session_origin() {  # sj_session_origin <transcript> [fallback_cwd]
  local origin=""
  if [ -s "${1:-}" ] && declare -F sjh_session_cwd >/dev/null 2>&1; then
    origin="$(sjh_session_cwd "$1" 2>/dev/null)"
  fi
  printf '%s' "${origin:-${2:-}}"
}

# Human-readable relpath for a transcript, under the per-host `readable/` tree:
#   <project>/<date>_<topic>__<sid8>   (project = basename of the session's ORIGIN cwd — see
#   sj_session_origin; topic = first real user prompt, slugified).
#
# <cwd> and <topic> are optional: a caller that has a harness adapter loaded passes what the
# adapter extracted (transcripts are not all JSONL). Omitted, they are read from the file itself in
# the Claude/JSONL shape — which is what makes this work for backfill, where there is no session.
sj_readable_relpath() {  # sj_readable_relpath <transcript> <session_id> [cwd] [topic]
  local src="$1" sid="$2" cwd="${3:-}" topic="${4:-}" project d
  if ! command -v jq >/dev/null 2>&1; then printf 'misc/%s' "${sid:0:8}"; return; fi
  [ -n "$cwd" ] || cwd="$(jq -rs '[ .[] | select(.cwd!=null) | .cwd ][0] // ""' "$src" 2>/dev/null)"
  project="$(basename "${cwd:-misc}")"; [ -n "$project" ] && [ "$project" != "/" ] || project="misc"
  [ -n "$topic" ] || topic="$(sj_session_topic "$src")"
  topic="$(sj_slugify "$topic" 40)"
  [ -n "$topic" ] || topic="session"
  d="$(sj_transcript_date "$src")"
  printf '%s/%s_%s__%s' "$project" "$d" "$topic" "$(sj_session_handle "$sid")"
}

# The 8-character handle a session is known by: what the readable filename ends with, what /sjrecall
# shows, and what you hand to /sjresume. The first 8 characters of the id, unless the harness gives
# something better — opencode ids are `ses_<base62>`, where the first 8 would be mostly the prefix.
# Adapter-aware but not adapter-dependent: backfill has no adapter loaded and still gets a handle.
sj_session_handle() {  # sj_session_handle <session_id>
  if declare -F sjh_session_handle >/dev/null 2>&1; then sjh_session_handle "$1"
  else printf '%.8s' "$1"; fi
}

# Give plan files meaningful, date-prefixed names *in place*, so the relay tree (and the local
# plans/ dir) is browsable like readable/ instead of Claude Code's three-random-word names:
#   <date>_<topic>.md   (date = file mtime; topic = the plan's first markdown heading, slugified,
#   with a leading "Plan:"/"Plan -" stripped). Idempotent: files already named <YYYY-MM-DD>_… are
#   left untouched, so it can run on every ship. On a name clash with a *different* file a -N suffix
#   is added. Best-effort and silent — it must never fail the caller (the ship).
sj_normalize_plans() {  # sj_normalize_plans <plans_dir>
  local dir="$1" f base topic d target
  [ -d "$dir" ] || return 0
  for f in "$dir"/*.md; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$base" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*) continue ;; esac
    topic="$(grep -m1 -E '^#+[[:space:]]+' "$f" 2>/dev/null \
              | sed -E 's/^#+[[:space:]]+//; s/^[Pp]lan[[:space:]]*[:-][[:space:]]*//')"
    topic="$(sj_slugify "$topic" 50)"
    [ -n "$topic" ] || topic="${base%.md}"
    d="$(date -r "$f" +%F 2>/dev/null || date +%F)"
    target="$dir/${d}_${topic}.md"
    [ ! -e "$target" ] || [ "$target" = "$f" ] || target="$(sj_unique_path "$dir" "${d}_${topic}" md)"
    [ "$target" = "$f" ] || mv -- "$f" "$target" 2>/dev/null || true
  done
}

# Machine-local breadcrumb of the last transcript-relay outcome. It lives beside the pointer
# files (NOT in any synced repo) so a *silent* ship failure — e.g. an unauthorized/absent relay
# key on the receiver — surfaces at the next SessionStart instead of going unnoticed for days.
# Written by bin/ship-transcript.sh after the primary transcript push; read by hooks/sync-session.sh.
sj_ship_status_file() { printf '%s' "$HOME/.config/scrubjay/last-ship"; }
sj_record_ship() {  # sj_record_ship <ok|fail> <session_id> <backend> [rc]
  local result="$1" sid="$2" backend="$3" rc="${4:-0}" f
  f="$(sj_ship_status_file)"; mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  printf 'result=%s ts=%s host=%s backend=%s sid=%s rc=%s\n' \
    "$result" "$(date +%FT%T)" "$(sj_host)" "$backend" "${sid:0:8}" "$rc" > "$f" 2>/dev/null || true
  if [ "$result" = ok ]; then sj_step relay ok "shipped via $backend"
  else sj_step relay fail "$backend failed (rc=$rc)"; fi
}

# Same idea for cross-machine memory. memory-sync.sh warns on a failed push, but both its callers
# are hooks that redirect stderr to /dev/null (they must never write to a session's stream), so
# that warning reached nobody — a stale remote silently stranded weeks of memory on one machine.
# Written by bin/memory-sync.sh; read by hooks/sync-session.sh.
sj_memory_status_file() { printf '%s' "$HOME/.config/scrubjay/last-memory-sync"; }

# ONE LINE PER MODE, and that is the whole point. A session pulls at the start and pushes at the
# end, so a single-line breadcrumb meant the push always had the last word — and the push path
# legitimately short-circuits when there is nothing to publish, WITHOUT contacting the remote. A
# machine that could not reach its remote at all therefore ended every session reporting `ok`,
# overwriting the pull's `fail`. Observed on a host that had been cut off for weeks.
#
#   result=ok    the operation reached the remote and did what it says
#   result=fail  it tried and could not — the thing worth surfacing
#   result=skip  there was nothing to do, so the remote was never contacted. NOT a success claim:
#                it must never clear or mask a fail recorded by the other mode.
sj_record_memory_sync() {  # sj_record_memory_sync <ok|fail|skip> <pull|push> <remote> [detail]
  local result="$1" mode="$2" remote="$3" detail="${4:-}" f tmp
  f="$(sj_memory_status_file)"; mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  tmp="$f.tmp.$$"
  # The group's exit status is the printf's, not the grep's — see sj_clear_pending for why that
  # distinction matters when grep legitimately matches nothing.
  { [ -f "$f" ] && grep -v "^mode=$mode " "$f"
    printf 'mode=%s result=%s ts=%s host=%s remote=%s%s\n' \
      "$mode" "$result" "$(date +%FT%T)" "$(sj_host)" "$remote" "${detail:+ detail=$detail}"
  } > "$tmp" 2>/dev/null && mv "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  case "$result" in
    ok)   sj_step memory ok "${mode}ed" ;;
    skip) sj_step memory skip "$(printf '%s' "${detail:-nothing to $mode}" | tr '-' ' ')" ;;
    *)    sj_step memory fail "$mode failed${detail:+ ($detail)}" ;;
  esac
  return 0
}

# --- run progress ------------------------------------------------------------------------------
# A hook is silent by contract (its stdout lands in the session's context), so /sjlog and /sjsync
# used to answer a bare ✓ with nothing behind it. A run now records one line per step to
# $SCRUBJAY_PROGRESS — TSV <epoch> <step> <state> <detail>, state run|ok|fail|skip — which
# sj_progress_render prints for the command and the Claude Code mod (mods/scrubjay-ui) follows
# live. One file per kind of run, newest wins: a view of what is happening, not a log. Children
# inherit the variable, so a step finished in a backgrounded child lands as it finishes; lines
# are short single writes in append mode, so concurrent children do not interleave.
# SCRUBJAY_PROGRESS unset → every call here is a no-op.
# sj_quiet_minutes <H[:MM]> — minutes after midnight, or fail on anything else (SCRUBJAY_QUIET_HOURS)
sj_quiet_minutes() {
  local h m
  case "$1" in
    [0-9]|[0-9][0-9]) h="$1"; m=0 ;;
    [0-9]:[0-5][0-9]|[0-9][0-9]:[0-5][0-9]) h="${1%%:*}"; m="${1#*:}" ;;
    *) return 1 ;;
  esac
  h=$((10#$h)); m=$((10#$m))
  [ "$h" -le 24 ] || return 1
  printf '%s' $(( (h * 60 + m) % 1440 ))
}

sj_progress_dir() { printf '%s' "${SCRUBJAY_RUN_DIR:-$HOME/.scrubjay/run}"; }
sj_progress_begin() {  # sj_progress_begin <op> [label]   (exports SCRUBJAY_PROGRESS)
  local d; d="$(sj_progress_dir)"
  mkdir -p "$d" 2>/dev/null || return 0
  SCRUBJAY_PROGRESS="$d/$1.tsv"; export SCRUBJAY_PROGRESS
  printf '%s\t#begin\t%s\t%s\n' "$(date +%s)" "$1" "${2:-}" > "$SCRUBJAY_PROGRESS" 2>/dev/null \
    || unset SCRUBJAY_PROGRESS
  return 0
}
sj_step() {  # sj_step <step> <run|ok|fail|skip> [detail]
  [ -n "${SCRUBJAY_PROGRESS:-}" ] || return 0
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$(printf '%s' "${3:-}" | tr '\t\n' '  ')" \
    >> "$SCRUBJAY_PROGRESS" 2>/dev/null
  return 0
}
sj_progress_end() { sj_step '#end' 'done'; }
# The run as a short aligned block: a header, then one line per step in the order it started, at
# its last state. A step still `run` after #end never reported back (not configured, or bailed
# early) — shown as skipped, never as a success.
sj_progress_render() {  # sj_progress_render [file]
  local f="${1:-${SCRUBJAY_PROGRESS:-}}"
  [ -n "$f" ] && [ -s "$f" ] || return 0
  awk -F'\t' '
    $2 == "#begin" { t0 = $1; op = $3; label = $4; next }
    $2 == "#end"   { t1 = $1; ended = 1; next }
    { if (!($2 in st)) order[++n] = $2
      st[$2] = $3; det[$2] = $4; if (length($2) > w) w = length($2) }
    END {
      hdr = "scrubjay " op; if (label != "") hdr = hdr " · " label
      if (ended) hdr = hdr " · " (t1 - t0) "s"
      print hdr
      fmt = "  %s %-" w "s  %s\n"
      for (i = 1; i <= n; i++) {
        s = st[order[i]]; d = det[order[i]]
        if (s == "run" && ended) { s = "skip"; if (d == "") d = "did not report" }
        icon = (s == "ok") ? "✓" : (s == "fail") ? "✗" : (s == "skip") ? "–" : "…"
        printf fmt, icon, order[i], d
      }
    }' "$f"
}

# --- pending receiver authorization -----------------------------------------------------------
# On the peer-to-peer backends a new machine CANNOT authorize itself: onboarding prints an
# authorized_keys line that a human with root on the receiver must paste. That is deliberate. The
# consequence is that a freshly onboarded host is *expected* to fail every sync until that happens
# — so "not yet authorized" is a normal, resumable state, not an error, and it needs to be recorded
# rather than inferred. Without this the host looks configured, silently syncs nothing, and the
# user has to remember to re-run the publish by hand afterwards (which is how a host sat stranded).
#
# One line per waiting subsystem, TSV: <subsystem> <probe-kind> <probe-target>
#   probe-kind  ssh -> reachable when ssh does NOT exit 255 (the relay key's forced command
#                      refuses every command by design, so only ssh's own 255 means "no")
#               git -> reachable when `git ls-remote` succeeds
sj_pending_file() { printf '%s' "$HOME/.config/scrubjay/pending-authorization"; }

sj_record_pending() {  # sj_record_pending <subsystem> <ssh|git> <target>
  local sub="$1" kind="$2" tgt="$3" f tmp
  f="$(sj_pending_file)"; mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  tmp="$f.tmp.$$"
  { [ -f "$f" ] && grep -v "^$sub	" "$f"; printf '%s\t%s\t%s\n' "$sub" "$kind" "$tgt"; } \
    > "$tmp" 2>/dev/null && mv "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  return 0
}

sj_clear_pending() {  # sj_clear_pending <subsystem>
  local sub="$1" f tmp; f="$(sj_pending_file)"; [ -f "$f" ] || return 0
  tmp="$f.tmp.$$"
  # NB: `grep -v` exits 1 when it prints nothing, which is exactly the case where the LAST pending
  # entry is being cleared — branching on its exit code would leave the file behind forever and
  # keep reporting a wait that is over. Judge by the output, not the status.
  grep -v "^$sub	" "$f" > "$tmp" 2>/dev/null || true
  if [ -s "$tmp" ]; then mv "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else rm -f "$tmp" "$f" 2>/dev/null; fi          # nothing left waiting: drop the file entirely
  return 0
}

sj_pending_authorized() {  # sj_pending_authorized <ssh|git> <target>  -> 0 when it now works
  local kind="$1" tgt="$2"
  case "$kind" in
    ssh) sj_timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=8 "$tgt" true >/dev/null 2>&1
         [ "$?" != 255 ] ;;
    git) GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=8' \
           sj_timeout 20 git ls-remote "$tgt" HEAD >/dev/null 2>&1 ;;
    *)   return 1 ;;
  esac
}

# --- session hand-off (bin/sj-resume.sh) ------------------------------------------------------
# Where a session lives locally, and how a harness encodes a project into a directory name, are
# harness-specific — they moved to bin/adapters/<harness>.sh (sjh_project_dir / sjh_slug).

# --- the catalogue: one writer, one reader ------------------------------------------------------

# Append this machine's catalogue row for ONE session. The sole writer of the log-line format —
# hooks/log-session.sh writes it when a session ends, bin/sj-reconcile.sh writes it for a session
# that ended without ever reaching the hook. It lives here, next to sj_log_catalogue (the reader),
# because the line IS the interface: sjmcp's _LOG regex and sj_log_catalogue's pipe-split both
# parse it, and tests/test_log.sh pins its shape. A second place that formatted it would drift.
#
# Returns 0 when a row was written, 1 when there was nothing to write (the row is already current,
# or the session recorded nothing) — callers count on that to decide whether to push.
#
# <ts> and <topic> may be empty: ts defaults to now, topic to sj_session_topic's. Both are
# parameters rather than reads of the ambient environment so the function stays testable — the
# `/sjlog` essence (SCRUBJAY_TOPIC) is passed in by the hook, not picked up here.
#
# Write-once by default: a session's first turn writes its row, titled by the first real prompt,
# with no model call. <mode> `refresh` (session end, /sjlog) appends a superseding copy when
# anything moved — turns, size, topic — keeping the first row's time. Only a refresh asks a small
# model to title the session (sj_ai_topic), and only when it has prompts the last title did not see
# (prompts=<n>). An /sjlog essence (essence=1) is only ever replaced by another essence, and a
# failed model call never downgrades a model title. Appending rather than editing keeps logs/*.log
# append-only for `merge=union`; every reader takes the LAST row per session.
sj_log_row() {  # sj_log_row <log> <sid> <cwd> <transcript> <harness> <host> <ts> <topic> [refresh]
  local log="$1" sid="$2" cwd="$3" tpath="$4" harness="$5" host="$6" ts="$7" topic="${8:-}"
  local mode="${9:-}" model="" turns="" size=0 last="" prevtopic="" essence="" aimark="" line
  local summary="" ai="" from="" mark=""

  # A session with no transcript produced no records at all: nothing is shipped for it and nothing
  # is rendered, so a row would advertise an archive entry that does not exist. This is not
  # hypothetical — a session ended without a single user turn (open the harness and /clear, or quit
  # straight away) still fires SessionEnd, naming a transcript_path that was never written. `-s`
  # covers both the missing file and the empty one.
  [ -s "${tpath:-}" ] || return 1
  [ -n "$sid" ] || return 1
  last="$(grep "session=$sid" "$log" 2>/dev/null | tail -n 1)"
  if [ -n "$last" ]; then
    [ "$mode" = refresh ] || return 1                       # write-once per session
    ts="${last%% | *}"
    prevtopic="$(printf '%s' "$last" | awk -F' [|] ' '{ t = $4; gsub(/^"|"$/, "", t); print t }')"
  fi
  [ -n "$ts" ] || ts="$(date '+%Y-%m-%d %H:%M')"

  # Topic: the caller's (an /sjlog essence) wins; an earlier essence is kept.
  if [ -n "$topic" ]; then essence=" | essence=1"
  else case "$last" in *' | essence=1'*) topic="$prevtopic"; essence=" | essence=1" ;; esac; fi
  # A scheduled job run (bin/sj-job.sh sets SCRUBJAY_JOB/_RUN/_TRIGGER for its agent) is titled by
  # the job and the day: its prompt is the same every run, and a model title per run says nothing.
  # Only the run's own session (SCRUBJAY_JOB_SESSION): its SessionStart reconciles OTHER sessions
  # with the same env, and those are no part of the run. Kept from an earlier row otherwise.
  local job="" jrun="" jtrig=""
  if [ -n "${SCRUBJAY_JOB:-}" ] && [ "${SCRUBJAY_JOB_SESSION:-}" = "$sid" ]; then
    job="$SCRUBJAY_JOB" jrun="${SCRUBJAY_RUN:-}" jtrig="${SCRUBJAY_TRIGGER:-}"
  else
    job="$(printf '%s' "$last" | grep -o ' | job=[^ |]*' | tail -n 1)"; job="${job#* | job=}"
    jrun="$(printf '%s' "$last" | grep -o ' | run=[^ |]*' | tail -n 1)"; jrun="${jrun#* | run=}"
    jtrig="$(printf '%s' "$last" | grep -o ' | trigger=[^ |]*' | tail -n 1)"; jtrig="${jtrig#* | trigger=}"
  fi
  case "$job$jrun$jtrig" in *[!0-9A-Za-z_.-]*) job="" jrun="" jtrig="" ;; esac
  # A task agent (`sj ctl run` launches it with --session-id and sets SCRUBJAY_TASK_SESSION/_PARENT):
  # task=<the starting session's id>, or task=person when a human ran sj ctl run. Same rule as a job.
  local task=""
  if [ -n "${SCRUBJAY_TASK_SESSION:-}" ] && [ "$SCRUBJAY_TASK_SESSION" = "$sid" ]; then task="${SCRUBJAY_TASK_PARENT:-person}"
  else task="$(printf '%s' "$last" | grep -o ' | task=[^ |]*' | tail -n 1)"; task="${task#* | task=}"; fi
  case "$task" in *[!0-9A-Za-z_.-]*) task="" ;; esac
  [ -z "$topic" ] && [ -n "$job" ] && topic="$job · ${ts%% *}"
  # Else, on a refresh, a small model's title — billed only for prompts it has not titled yet.
  local prompts n
  if [ -z "$topic" ] && [ "$mode" = refresh ] && [ "$harness" = claude ] \
     && [ "${SCRUBJAY_AI_TOPIC:-1}" != 0 ]; then
    prompts="$(sj_session_topic "$tpath" prompts)"
    n="$(printf '%s' "$prompts" | jq 'length' 2>/dev/null)" || n=0
    case "$last" in
      *" | prompts=$n"|*" | prompts=$n | "*) topic="$prevtopic"; aimark=" | prompts=$n"
        summary="$(sj_row_summary "$last")" ;;
      *) if [ "${n:-0}" -gt 0 ] && ai="$(sj_ai_topic "$prompts" "$(sj_session_last_reply "$tpath")")"; then
           topic="${ai%%$'\n'*}"; aimark=" | prompts=$n"
           case "$ai" in *$'\n'*) summary="${ai#*$'\n'}" ;; esac
         fi ;;
    esac
    # A failed call never downgrades a model title to the first prompt.
    if [ -z "$topic" ]; then
      case "$last" in *" | prompts="*)
        topic="$prevtopic"; summary="$(sj_row_summary "$last")"
        aimark="$(printf '%s' "$last" | grep -o ' | prompts=[0-9]*' | tail -n 1)" ;;
      esac
    fi
  fi
  # Else the first real user prompt. The adapter knows how to read its own transcript format;
  # sj_session_topic is the Claude/JSONL shape and the fallback for a caller with no adapter
  # loaded (backfill).
  if [ -z "$topic" ]; then
    if declare -F sjh_session_topic >/dev/null 2>&1; then topic="$(sjh_session_topic "$tpath")"
    else topic="$(sj_session_topic "$tpath")"; fi
  fi
  # model + turns in one pass (the transcript can be tens of MB); TSV, empty fields are fine.
  if declare -F sjh_session_meta >/dev/null 2>&1; then
    IFS=$'\t' read -r model turns < <(sjh_session_meta "$tpath")
  fi
  # A transcript can hold no user record at all (a resumed session whose only records are the
  # harness's own). Those ARE real sessions with a real archive entry, so they keep their row —
  # only the topic degrades. bin/sj-topics.sh can fill it in later, from the archived copy.
  [ -n "$topic" ] || topic="(no text)"
  # One writer of the "safe in a row" rule, so the backfill path cannot drift from this one.
  topic="$(sj_topic_sanitize "$topic")"
  size="$(sj_size "$tpath")" || size=0
  # Lineage: only a forked session carries `forked_from=`, and only an id-shaped one.
  local fork=""
  declare -F sjh_session_parent >/dev/null 2>&1 && fork="$(sjh_session_parent "$tpath")"
  case "$fork" in *[!0-9A-Za-z_-]*) fork="" ;; esac
  # A hand-off: `resumed_from=<host>:<sid>`, from the mark sj-resume.sh left (this session continued
  # one from another machine, or carried one over from another harness), else as an earlier row said.
  if mark="$(sj_resume_take "$sid" "$harness" "$cwd")"; then from="$mark"
  else from="$(printf '%s' "$last" | grep -o ' | resumed_from=[^ |]*' | tail -n 1)"; from="${from#* | resumed_from=}"; fi
  case "$from" in *[!0-9A-Za-z_.:-]*) from="" ;; esac
  # The summary goes last: it is the one field of free prose. A row titled another way (an /sjlog
  # essence, no model this time) keeps the one an earlier row had.
  [ -n "$summary" ] || summary="$(sj_row_summary "$last")"
  summary="$(sj_topic_sanitize "$summary" 300)"

  # Everything after `harness=` is an additive `key=value` field: a line written before a field
  # existed simply lacks it, and the readers report it as "-"/empty. A `token=` field is reserved
  # for a later pass — the readers already tolerate trailing fields they don't know.
  line="$(printf '%s | %s | %s | "%s" | session=%s | harness=%s | model=%s | turns=%s | size=%s%s' \
    "$ts" "$host" "$cwd" "$topic" "$sid" "$harness" "$model" "$turns" "$size$aimark$essence" \
    "${fork:+ | forked_from=$fork}${from:+ | resumed_from=$from}${job:+ | job=$job | run=$jrun | trigger=$jtrig}${task:+ | task=$task}${summary:+ | summary=$summary}")"
  [ "$line" = "$last" ] && return 1        # nothing moved: nothing to push either
  printf '%s\n' "$line" >> "$log"
  [ -n "$mark" ] && sj_resume_done "$sid" "$harness" "$cwd"
  return 0
}

# The id of the session a command runs in, when the harness says so: SCRUBJAY_SESSION_ID if set,
# else Claude Code's CLAUDE_CODE_SESSION_ID (it exports it to every command it runs). Searching the
# transcripts for the folder instead guesses, and a transcript that merely mentions a folder (one
# that read another session's records) was taken for the session running there.
sj_live_sid() {
  if [ -n "${SCRUBJAY_SESSION_ID:-}" ]; then printf '%s' "$SCRUBJAY_SESSION_ID"
  elif [ "$(sj_harness)" = claude ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then printf '%s' "$CLAUDE_CODE_SESSION_ID"
  else return 1; fi
}

# A row's summary (the last field, free prose), or nothing.
sj_row_summary() { case "$1" in *' | summary='*) printf '%s' "${1##* | summary=}" ;; esac; }

# The agent's last words in a Claude transcript: what the session ended on, for the summary. Read
# from the tail only, since a transcript can be tens of MB.
sj_session_last_reply() {  # sj_session_last_reply <transcript.jsonl>
  [ -f "${1:-}" ] || return 0
  tail -n 300 "$1" 2>/dev/null | jq -r 'select(.type == "assistant")
      | [.message.content[]? | select(.type == "text") | .text] | join("\n") | select(. != "")' 2>/dev/null \
    | tail -c 1500
}

# sj_agent_vars — the names of the variables in this environment that belong to the agent this runs
# under (its session id, pid, messaging socket, presence file …), one a line. Something that becomes
# an agent of its own, or a server whose environment every later agent inherits, must not carry them.
sj_agent_vars() {
  local v
  for v in $(compgen -e); do
    case "$v" in
      CLAUDECODE|CLAUDE_PID|CLAUDE_EFFORT|CLAUDE_CODE_SESSION_*|CLAUDE_CODE_CHILD_*|CLAUDE_CODE_MESSAGING_*|\
      CLAUDE_CODE_ENTRYPOINT|CLAUDE_CODE_EXECPATH|CLAUDE_CODE_BRIDGE_*|CLAUDE_CLIENT_PRESENCE_FILE) printf '%s\n' "$v" ;;
    esac
  done
}

# sj_login_shell — the user's login shell from the account database, else $SHELL. Not $SHELL first:
# cron sets it to /bin/sh.
sj_login_shell() {
  local u sh=""
  u="$(id -un 2>/dev/null)"
  if sj_has getent; then sh="$(getent passwd "$u" 2>/dev/null | cut -d: -f7)"
  elif sj_has dscl; then sh="$(dscl . -read "/Users/$u" UserShell 2>/dev/null | awk '{print $2}')"; fi
  [ -n "$sh" ] && [ -x "$sh" ] || sh="${SHELL:-/bin/sh}"
  printf '%s' "$sh"
}

# sj_hc <args…> — herdr-core's hc (SJ_HC_BIN in tests) without the agent's variables, and with the
# login shell as SHELL: a call that finds no core starts one, and every terminal takes that core's
# environment, its shell included (the reaper's cron call after a reboot would make it /bin/sh).
sj_hc() {
  local unset_args=() v
  for v in $(sj_agent_vars); do unset_args+=(-u "$v"); done
  env ${unset_args[@]+"${unset_args[@]}"} SHELL="$(sj_login_shell)" "${SJ_HC_BIN:-hc}" "$@"
}

# Where kept agents live: the keeper (bin/keepers/<SCRUBJAY_KEEPER>.sh, default tmux; contract in
# bin/keepers/README.md). sj-reap (never reap an attached agent), sj-notify (push only when nobody is
# looking) and sj (attach, resume, the login offer) go through it rather than through tmux.
sj_keeper() { printf '%s' "${SCRUBJAY_KEEPER:-tmux}"; }

# sj_load_keeper — define the sjk_* functions of this machine's keeper. An unknown one is said once and
# replaced by the none keeper (bin/keepers/none.sh), returning 1: its callers still have every sjk_*,
# so only what needs a keeper (attach, reap) stops.
sj_load_keeper() {
  local k f
  k="$(sj_keeper)"
  [ "${_SJ_KEEPER_LOADED:-}" = "$k" ] && return 0
  [ "${_SJ_KEEPER_LOADED:-}" = "none:$k" ] && return 1
  f="$(sj_app)/bin/keepers/$k.sh"
  if [ ! -f "$f" ]; then
    echo "scrubjay: unknown keeper '$k' (no $f): agents are kept nowhere — check SCRUBJAY_KEEPER" >&2
    # shellcheck source=bin/keepers/none.sh
    . "$(sj_app)/bin/keepers/none.sh"
    _SJ_KEEPER_LOADED="none:$k"
    return 1
  fi
  # shellcheck source=/dev/null  # keeper chosen at runtime; see bin/keepers/<keeper>.sh
  . "$f"
  _SJ_KEEPER_LOADED="$k"
}

# sj_keeper_place_of <pid> [places-tsv] — the place line (sjk_places) whose root is <pid> or an ancestor
sj_keeper_place_of() {
  local p="$1" places line
  sj_load_keeper 2>/dev/null
  if [ $# -ge 2 ]; then places="$2"; else places="$(sjk_places)"; fi
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null || return 1
    line="$(awk -F '\t' -v p="$p" '$1 == p {print; exit}' <<<"$places")"
    [ -n "$line" ] && { printf '%s' "$line"; return 0; }
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
  done
  return 1
}

# Task agents: what `sj ctl run` starts, unless --keep. One file per kept session, <run>/tasks/<group>,
# of key=value lines: parent (the starting session's id), worktree, repo, base, branch (with
# --worktree), sent (prompts the parent sent after the first), started. bin/sj-reap.sh stops a task
# agent once its turn has ended and it sat idle, or its parent is gone, and then removes a clean worktree.
sj_task_file() { printf '%s/tasks/%s' "$(sj_progress_dir)" "$1"; }
sj_task_get() {  # sj_task_get <group> <key> — its value, empty when none; 1 when <group> is no task
  local f; f="$(sj_task_file "$1")"
  [ -f "$f" ] || return 1
  sed -n "s/^$2=//p" "$f" | tail -n 1
}
sj_task_set() {  # sj_task_set <group> <key> <value> — the last line of a key wins
  local f; f="$(sj_task_file "$1")"
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  printf '%s=%s\n' "$2" "$3" >> "$f"
}

# Hand-off marks: sj-resume.sh leaves one when it stages a session here, and the first catalogue row
# written for the session that continues it records where it came from (`resumed_from=`). A native
# resume keeps the session id, so the mark is keyed by it. A carry-over into another harness starts a
# NEW session whose id nobody knows yet, so that mark is keyed by harness + folder and claimed by the
# first session there within a day.
sj_resume_dir() { printf '%s/resumed' "$(sj_progress_dir)"; }
_sj_resume_ctx() { printf 'ctx.%s.%s' "$1" "$(printf '%s' "$2" | cksum | cut -d' ' -f1)"; }
sj_resume_mark() {  # sj_resume_mark <src_host> <src_sid> native <sid> | context <harness> <cwd>
  local d f; d="$(sj_resume_dir)"; mkdir -p "$d" 2>/dev/null || return 0
  case "$3" in
    native)  f="$d/$4" ;;
    context) f="$d/$(_sj_resume_ctx "$4" "$5")" ;;
    *) return 0 ;;
  esac
  printf '%s:%s\n' "$1" "$2" > "$f" 2>/dev/null || true
}
sj_resume_take() {  # sj_resume_take <sid> <harness> <cwd> — prints "<host>:<sid>", 1 when none
  local d f; d="$(sj_resume_dir)"
  f="$d/$1"
  if [ ! -f "$f" ]; then
    f="$d/$(_sj_resume_ctx "$2" "$3")"
    [ -f "$f" ] || return 1
    [ $(( $(date +%s) - $(sj_mtime "$f") )) -lt 86400 ] || { rm -f "$f"; return 1; }
    # A carry-over names its source; the source itself is not "resumed from" its own mark.
    case "$(cat "$f")" in *":$1") return 1 ;; esac
  fi
  head -n 1 "$f"
}
sj_resume_done() {  # sj_resume_done <sid> <harness> <cwd>
  local d; d="$(sj_resume_dir)"
  rm -f "$d/$1" "$d/$(_sj_resume_ctx "$2" "$3")" 2>/dev/null
  return 0
}

# A short title for a session, from a small model reading its prose prompts (JSON array, as
# `sj_session_topic <f> prompts` emits it). Best-effort and bounded: any failure returns 1 and the
# caller keeps the deterministic topic. The child loads no settings — so none of scrubjay's hooks
# — and keeps no transcript; SCRUBJAY_NO_HOOKS=1 is the second lock. SCRUBJAY_AI_TOPIC=0 opts out.
sj_ai_topic() {  # sj_ai_topic <prompts-json> [last-reply] — prints the title, then the summary line
  [ "${SCRUBJAY_AI_TOPIC:-1}" != 0 ] && sj_has claude || return 1
  local digest out title summary
  digest="$(printf '%s' "$1" | jq -r 'if length > 12 then .[:4] + ["..."] + .[-8:] else . end
            | map("- " + .[:300]) | join("\n")' 2>/dev/null | head -c 4000)"
  [ -n "$digest" ] || return 1
  out="$(cd "${TMPDIR:-/tmp}" && {
      printf '%s\n\n' 'Title and summarise this coding session for a catalogue, from the user prompts below (in order) and the agent'"'"'s last reply. Reply with exactly two lines:
TITLE: at most 10 words, plain text. If the session genuinely changed subject, name its two or three topics as "X + Y". Never title it by a lookup or slash command.
SUMMARY: one or two plain sentences, at most 40 words: what was done or decided, and where it was left.'
      printf 'User prompts:\n%s\n' "$digest"
      if [ -n "${2:-}" ]; then printf '\nThe agent'"'"'s last reply:\n%s\n' "$2"; fi
    } | SCRUBJAY_NO_HOOKS=1 sj_timeout "${SCRUBJAY_AI_TOPIC_TIMEOUT:-30}" claude -p \
      --model haiku --no-session-persistence --setting-sources "" --tools "" \
      --strict-mcp-config --disable-slash-commands 2>/dev/null)" || return 1
  out="$(printf '%s\n' "$out" | tr -d '*#`')"
  title="$(printf '%s\n' "$out" | sed -n 's/^ *TITLE: *//p' | head -n 1)"
  summary="$(printf '%s\n' "$out" | sed -n 's/^ *SUMMARY: *//p' | head -n 1)"
  # A reply that ignored the format still has a usable first line: the title, without a summary.
  [ -n "$title" ] || title="$(printf '%s\n' "$out" | awk 'NF { print; exit }')"
  title="$(sj_topic_sanitize "$title")"
  [ -n "$title" ] || return 1
  printf '%s' "$title"
  summary="$(sj_topic_sanitize "$summary" 300)"
  [ -n "$summary" ] && printf '\n%s' "$summary"
  return 0
}

# Commit + push EVERYTHING in the data repo. Shared by the session-end hook and sj-reconcile.sh:
# it is ~30 lines of hard-won wedge-proofing (see below) and must not exist twice.
#
# .gitignore blocks secrets/transcripts (*.credentials*, *.jsonl, .claude.json), so `git add -A`
# can never stage those. Best-effort and silent by contract — it must never fail its caller.
sj_data_push() {  # sj_data_push <commit-message>
  local msg="$1" data
  [ "${SCRUBJAY_LOG_NOGIT:-0}" = "1" ] && return 0
  data="$(sj_data 2>/dev/null)" || return 0
  [ -n "$data" ] && [ -d "$data/.git" ] || return 0
  (
    cd "$data" || exit 0

    # Self-heal before touching anything. A previous session's push fallback may have left an
    # interrupted rebase/merge (a conflict, or — more insidiously — a commit that went empty and
    # made rebase pause). If we don't clear it, `git add -A` below commits onto the DETACHED rebase
    # HEAD (even baking conflict markers into files), every push silently no-ops, and the wedge
    # compounds one commit per session. This is exactly the July-2026 henpi failure. Aborting is
    # safe: it just drops the partial replay; our content lives in the working tree and re-commits
    # cleanly.
    if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
      git rebase --abort 2>/dev/null || true
    elif [ -f .git/MERGE_HEAD ]; then
      git merge --abort 2>/dev/null || true
    fi
    # Commits on a detached HEAD can never push — bail rather than orphan work.
    git symbolic-ref -q HEAD >/dev/null 2>&1 || exit 0

    git add -A 2>/dev/null
    git diff --cached --quiet 2>/dev/null && exit 0   # nothing to commit
    # Never commit a tree carrying conflict markers (unambiguous start/end lines).
    git diff --cached | grep -qE '^\+(<{7} |>{7} )' && exit 0
    git commit -q -m "$msg" 2>/dev/null || exit 0
    if ! sj_timeout 20 git push -q 2>/dev/null; then
      # Remote moved on: rebase our commit onto it and retry. What makes this wedge-proof where a
      # bare `git pull --rebase` was not is that nothing here can stop on a conflict:
      #   * append-only logs union both sides (.gitattributes: logs/*.log merge=union);
      #   * for any *shared* file that genuinely diverged — e.g. plugins/known_marketplaces.json
      #     or settings — `-X ours` takes origin's copy (during a rebase "ours" is the upstream we
      #     replay onto) instead of pausing. A machine's auto-sync must never fork shared config;
      #     deliberate shared edits are made by hand, not by this fallback. A bare pull --rebase
      #     aborted on the first such conflict and left the machine's commits stacking locally
      #     forever — the July-2026 hensipi wedge.
      # Belt and suspenders: if anything still fails, abort so the next session starts clean.
      if sj_timeout 20 git fetch -q origin 2>/dev/null \
         && sj_timeout 30 git rebase -X ours -q origin/main 2>/dev/null; then
        sj_timeout 20 git push -q 2>/dev/null || true
      else
        git rebase --abort 2>/dev/null || true
      fi
    fi
  ) >/dev/null 2>&1 || true
  return 0
}

# A topic, made safe to sit in a catalogue row. The row quotes the topic and separates its fields
# with ` | `, so a stray `"` or `|` inside one derails both readers (sjmcp's _LOG regex and the
# pipe-split in sj_log_catalogue / bin/sj-catalogue.sh) — the field count shifts and the row is
# read as a different session or as no session at all. Also flattened to one line and capped, so a
# pasted paragraph cannot become a 4 KB row. One writer of this rule, two callers:
# hooks/log-session.sh when a session ends, bin/sj-topics.sh when it backfills a missing topic.
sj_topic_sanitize() {  # sj_topic_sanitize <text> [maxlen]
  local t="$1"
  t="$(printf '%s' "$t" | tr '\n\t' '  ' | sed 's/  */ /g; s/^ *//; s/ *$//')"
  t="${t//\"/}"; t="${t//|//}"
  printf '%.*s' "${2:-100}" "$t"
}

# Rewrite one catalogue row's topic, leaving every other byte of it alone — the date, host, cwd,
# session id and trailing key=value fields are the original session's facts and must not drift.
# Anchored on the ` | "` that opens the topic and the `" | session=` that closes it, both of which
# are unambiguous because sj_topic_sanitize has already removed every other `"` from the field.
# Fails (1) on a line that is not a session row, so a caller cannot append a mangled one.
sj_log_retopic() {  # sj_log_retopic <line> <topic>
  local line="$1" topic="$2" pre post
  case "$line" in *' | "'*'" | session='*) ;; *) return 1 ;; esac
  pre="${line%%' | "'*}"
  post="${line#*'" | session='}"
  printf '%s | "%s" | session=%s' "$pre" "$topic" "$post"
}

# Every host's sessions, newest first, from the data repo's logs/ — which already carries
#   <ts> | <host> | <cwd> | "<topic>" | session=<sid> | harness=<name>
# for every session ever ended, and rides the data repo to every machine. This is the *catalogue*
# (what can I resume, and what was it about); the archive itself stays authoritative for the path,
# via transport_resolve. Emits TSV: <ts> <host> <sid> <cwd> <topic> <harness>.
#
# `harness=` only exists on lines written since scrubjay went multi-harness; older ones report "-".
#
# LAST LINE PER session= WINS. bin/sj-topics.sh gives a topic-less session a topic by *appending* a
# corrected copy of its row, never by editing the original — logs/*.log ride git with `merge=union`
# (.gitattributes) precisely because every host only ever appends to its own file, and rewriting a
# line in place forfeits that and conflicts on the next rebase. The cost of appending is that a
# session can legitimately have two rows, so every reader of these files resolves them the same
# way: the later row supersedes the earlier one. See the same rule in bin/sj-catalogue.sh and in
# mcp/sjmcp_server.py's _iter_logs.
sj_log_catalogue() {  # sj_log_catalogue [limit] — TSV: ts host sid cwd topic harness summary
  local limit="${1:-0}" data
  data="$(sj_data)" || return 1
  # The newest row per session wins, by time and then by position: a session handed off to another
  # machine has rows in two hosts' files, which are read in name order, not time order. (A refresh
  # keeps its row's first time, so within one file the later line wins a tie.)
  awk -F' *\\| *' '
    { sid=""; harness="-"; summary=""
      for (i=1; i<=NF; i++) {
        if ($i ~ /^session=/) sid=substr($i, 9)
        if ($i ~ /^harness=/) harness=substr($i, 9)
        if ($i ~ /^summary=/) summary=substr($i, 9)
      }
      if (sid == "") next
      if ((sid in at) && $1 < at[sid]) next
      at[sid] = $1
      topic=$4; gsub(/^"|"$/, "", topic)
      row[sid] = $1 "\t" $2 "\t" sid "\t" $3 "\t" topic "\t" harness "\t" summary }
    END { for (s in row) print row[s] }
  ' "$data"/logs/*.log 2>/dev/null | sort -r | { [ "$limit" -gt 0 ] && head -n "$limit" || cat; }
}

# --- reading an archive that is on this filesystem --------------------------------------------
# Shared by the `local` backend (NAS mount) and the `git` backend (the scrubjay-chats clone IS the
# archive). The `rsync-wg` backend has no filesystem view of the archive — its relay key is
# write-only by design — so it reaches these same two operations over the sjmcp SSH channel
# instead. See hooks/transports/*.sh.

# Locate every archived copy of a session. The same <sid> legitimately appears under SEVERAL hosts
# once it has been handed off (each host ships into its own <host>/ subtree), so this returns all
# of them and lets the caller pick — bin/sj-resume.sh takes the longest, since a hand-off only ever
# appends turns. <sid> may be an 8-hex prefix. Emits TSV: <relpath> <lines> <mtime-epoch>.
#
# Both transcript extensions are matched: .jsonl (Claude Code, Codex) and .json (a harness whose
# session export is a single document, e.g. opencode) — see sjh_transcript_ext. The glob is pinned
# to <host>/<slug>/ so the .json records *inside* a session's sidecar dirs can never match.
#
# <sid> matches anywhere in the filename, not just as a prefix, so the 8-char handle finds its
# session whatever the id looks like: `66a71b6f` resolves `ses_66a71b6f….json` the same way it
# resolves a UUID. Several matches are expected and handled by the caller (a handed-off session
# exists under every host it ran on, and an ambiguous handle is rejected rather than guessed).
sj_archive_resolve() {  # sj_archive_resolve <root> <sid|handle>
  local root="$1" sid="$2" f rel
  [ -n "$root" ] && [ -d "$root" ] || return 1
  for f in "$root"/*/*/*"$sid"*.jsonl "$root"/*/*/*"$sid"*.json; do
    [ -f "$f" ] || continue
    rel="${f#"$root"/}"
    printf '%s\t%s\t%s\n' "$rel" "$(wc -l < "$f" 2>/dev/null || echo 0)" \
      "$(date -r "$f" +%s 2>/dev/null || echo 0)"
  done
}

# Copy one archive entry (file or directory) out to <dst>. Read-only w.r.t. the archive.
#
# The lexical check is not enough on its own: every other host writes into this archive over the
# relay, so a symlink can be *inside* it without ever appearing in the path we were handed — and
# `cp` would follow it straight out of the tree. Resolve the entry and require it to still land
# under the root, the same way bin/sjmcp-serve.sh's confine() does for the SSH read path.
sj_archive_copy() {  # sj_archive_copy <root> <relpath> <dst>
  local root="$1" rel="$2" dst="$3" src="$1/$2" real_root real_src
  case "$rel" in /*|*..*) echo "sj: refusing unsafe archive path '$rel'" >&2; return 2 ;; esac
  real_root="$(sj_realpath "$root")" || return 1
  real_src="$(sj_realpath "$src")"  || return 1
  case "$real_src" in
    "$real_root"/*) ;;
    *) echo "sj: '$rel' escapes the archive root" >&2; return 2 ;;
  esac
  if   [ -d "$real_src" ]; then mkdir -p "$dst" && cp -a "$real_src/." "$dst/"
  elif [ -f "$real_src" ]; then mkdir -p "$(dirname "$dst")" && cp -f "$real_src" "$dst"
  else return 1; fi
}

# ---- jobs: scheduled agent runs (bin/sj-job.sh, docs/jobs.md) ----------------------------------
# Specs are authored config, so they live in the data repo and reach every host; each names the one
# host that runs it. Runs are records, so they live machine-locally under the run dir and travel
# with the transcripts: <archive>/<host>/jobs/<job>/<run-id>.run (JSON), .stream beside it. Never
# `.json`: the archive walkers would take a run record for a transcript.
sj_jobs_dir() { local d; d="$(sj_data 2>/dev/null)" || return 1; printf '%s/jobs' "$d"; }
sj_runs_dir() { printf '%s/jobs' "$(sj_progress_dir)"; }
sj_job_get() {  # sj_job_get <name> [args] — the spec as JSON (bin/sj-job.py spec); errors on stderr
  local f; f="$(sj_jobs_dir)/$1.toml"
  case "$1" in ''|*/*|.*) echo "sj: '$1' is not a job name" >&2; return 2 ;; esac
  [ -f "$f" ] || { echo "sj: no job '$1' ($(sj_pretty_path "$f"))" >&2; return 1; }
  python3 "$(sj_app)/bin/sj-job.py" spec "$f" ${2:+--args "$2"}
}
