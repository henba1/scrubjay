#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Apply shared + host-specific Claude config into ~/.claude.
#   - symlinks  <app>/hooks  and  <data>/claude-md/{CLAUDE.md,commands,agents,skills,output-styles}
#               plus <data>/shared/AGENTS.md as a user-level rule
#   - merges    <data>/settings/settings.base.json + <data>/hosts/<host>/claude/settings.json
#     into ~/.claude/settings.json (a real file, arrays unioned)
# Idempotent. Backs up real (non-symlink) targets only with --force.
set -euo pipefail

APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
FORCE=0; HOST=""

usage() { echo "usage: claude-sync.sh [--host NAME] [--force] [--version]"; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --host) CLAUDE_HOST="${2:?}"; export CLAUDE_HOST; shift 2;;
    --force) FORCE=1; shift;;
    -v|--version) echo "scrubjay $(sj_version)"; exit 0;;
    -h|--help) usage 0;;
    *) echo "unknown arg: $1" >&2; usage 1;;
  esac
done

HOST="$(sj_host)"
DATA="$(sj_data)"
HOSTDIR="$DATA/hosts/$HOST"
[ -d "$HOSTDIR" ] || {
  echo "ERROR: no host dir '$HOSTDIR'." >&2
  echo "Register it first:  bin/claude-register-host.sh --host $HOST" >&2
  exit 1
}

mkdir -p "$CLAUDE_DIR"
echo "host: $HOST  ->  $(sj_pretty_path "$CLAUDE_DIR")   (data: $(sj_pretty_path "$DATA"))"

link() {  # link <src> <dst>
  local src="$1" dst="$2" pdst; pdst="$(sj_pretty_path "$dst")"
  # Source gone (e.g. you deleted CLAUDE.md from the data repo): retract OUR symlink instead of
  # leaving it dangling. Only ever removes a link we made — one that still points at <src> — so a
  # real file, or a link the user aimed somewhere else, is never touched.
  if [ ! -e "$src" ]; then
    if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
      rm -f "$dst"; echo "  rm    $pdst (source no longer in the data repo)"
    fi
    return 0
  fi
  if [ -L "$dst" ]; then
    [ "$(readlink "$dst")" = "$src" ] && { echo "  ok    $pdst"; return 0; }
    rm -f "$dst"
  elif [ -e "$dst" ]; then
    if [ "$FORCE" = 1 ]; then mv "$dst" "$dst.bak.$(date +%s)"; echo "  bak   $pdst"
    else echo "  SKIP  $pdst (real file; rerun with --force)"; return 0; fi
  fi
  ln -s "$src" "$dst"; echo "  link  $pdst"
}

# Per-FILE symlinks into a real directory, from one or more sources. Slash commands come from TWO
# of them: the app repo ships the generic scrubjay commands (the /dc* family — anyone who installs
# scrubjay gets them), the data repo holds personal ones, and both must coexist in one dir. Later
# sources win on a name clash (so a personal command overrides the app's), and a REAL file the user
# put there is never touched. Output styles use the same shape with a single source.
#
# Converges in place rather than clearing and relinking: this runs at SessionStart while Claude Code
# is reading the same directory, and a session that read it mid-relink started without the commands
# that happened to be missing. A link already right is not touched; one that changes is swapped by
# rename; only links whose source is gone are removed.
link_files() {  # link_files <dst-dir> <label> <src-dir>...
  local dst="$1" label="$2"; shift 2
  [ -L "$dst" ] && { rm -f "$dst"; }                 # was a single dir-symlink (old layout)
  mkdir -p "$dst"
  _link_converge "$dst" file "$@"
  echo "  link  $(sj_pretty_path "$dst")/  ($label)"
}

# Per-DIRECTORY symlinks — the same idea one level up, for artefacts that are a folder rather than
# a file. A skill is <name>/SKILL.md plus whatever it bundles, and Claude Code follows a symlinked
# skill directory (reading SKILL.md from the target) and watches ~/.claude/skills for changes, so a
# `git pull` of the data repo lands mid-session the way the CLAUDE.md symlink does. A real
# directory the user created machine-locally is left alone, never replaced.
link_dirs() {  # link_dirs <dst-dir> <label> <src-dir>...
  local dst="$1" label="$2"; shift 2
  [ -L "$dst" ] && { rm -f "$dst"; }
  mkdir -p "$dst"
  _link_converge "$dst" directory "$@"
  echo "  link  $(sj_pretty_path "$dst")/  ($label)"
}

# The shared body. <kind> is file (*.md) or directory. For each name the LAST source dir that has
# it, as that kind, wins.
#
# A changed link is made under a temp name OUTSIDE <dst> (so no loader scanning <dst> ever sees it)
# and renamed over the old one, which is atomic: the name is never missing. `mv -T` (GNU) / `mv -h`
# (BSD) rename onto the link itself, rather than into the directory it points at. Temps left by a
# sync that died are swept; a live sync's are not.
_link_converge() {  # _link_converge <dst-dir> file|directory <src-dir>...
  local dst="$1" kind="$2"; shift 2
  local tdir; tdir="$(dirname "$dst")/.sj-link-tmp"
  ( shopt -s nullglob
    local ours='*.md' glob='*.md' is=-f
    [ "$kind" = directory ] && { ours='*'; glob='*/'; is=-d; }
    winner() {  # winner <name> <src-dir>... -> the last <src-dir>/<name> of this kind
      local name="$1" w="" d; shift
      for d in "$@"; do [ -d "$d" ] && test "$is" "$d/$name" && w="$d/$name"; done
      printf '%s' "$w"
    }
    swap() {  # swap <tmp> <dst>: rename the new link over the old one
      mv -Tf "$1" "$2" 2>/dev/null || mv -hf "$1" "$2" 2>/dev/null || { rm -f "$2"; mv -f "$1" "$2"; }
    }
    local f name src cur tmp pid
    mkdir -p "$tdir" || return 0
    for f in "$tdir"/.sj-link.* "$dst"/.sj-link.*; do   # stale temps (and the old in-place ones)
      [ -L "$f" ] || continue
      pid="${f##*/}"; pid="${pid#.sj-link.}"; pid="${pid%%.*}"
      case "$pid" in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
      [ "$pid" != "$$" ] && ! kill -0 "$pid" 2>/dev/null && rm -f "$f"
    done
    for f in "$dst"/$ours; do                        # retract our links whose source is gone
      [ -L "$f" ] || continue
      name="$(basename "$f")"
      [ -n "$(winner "$name" "$@")" ] || rm -f "$f"
    done
    for srcdir in "$@"; do
      [ -d "$srcdir" ] || continue
      for src in "$srcdir"/$glob; do
        src="${src%/}"; name="$(basename "$src")"
        [ "$(winner "$name" "$@")" = "$src" ] || continue   # a later source has this name
        if [ -e "$dst/$name" ] && [ ! -L "$dst/$name" ]; then
          echo "  SKIP  $(sj_pretty_path "$dst/$name") (real $kind)"; continue
        fi
        if [ -L "$dst/$name" ]; then
          cur="$(readlink "$dst/$name")"
          [ "$cur" = "$src" ] && continue
        fi
        tmp="$tdir/.sj-link.$$.$name"
        rm -f "$tmp"; ln -s "$src" "$tmp" && swap "$tmp" "$dst/$name"
      done
    done )
}

# Point a project's harness memory dir at the synced repo (<data>/memory/<host>/<project>/).
# Claude auto-writes/reads ~/.claude/projects/<project>/memory/; we make that a symlink so the
# files live in the data repo (synced) instead of stranded machine-locally. Migrates any
# existing real dir in first, never clobbering a memory already in the repo.
link_memory() {  # link_memory <repo-target-dir> <scrubjay-memory-path>
  local src="$1" dst="$2" pdst; pdst="$(sj_pretty_path "$dst")"
  if [ -L "$dst" ]; then
    [ "$(readlink "$dst")" = "$src" ] && { echo "  ok    $pdst"; return 0; }
    rm -f "$dst"                                   # repoint
  elif [ -d "$dst" ]; then                         # real dir from the harness — migrate, then replace
    mkdir -p "$src"
    ( shopt -s dotglob nullglob
      for f in "$dst"/*; do [ -e "$src/$(basename "$f")" ] || mv "$f" "$src/"; done )
    if [ -n "$(ls -A "$dst" 2>/dev/null)" ]; then
      echo "  WARN  $pdst still has files (name clash) — left as-is, not linked"; return 0
    fi
    rmdir "$dst" 2>/dev/null || rm -rf "$dst"
  elif [ -e "$dst" ]; then
    mv "$dst" "$dst.bak.$(date +%s)"
  fi
  mkdir -p "$src"
  ln -s "$src" "$dst"; echo "  link  $pdst -> $(sj_pretty_path "$src")"
}

# Register the sjmcp read-archive MCP server (the /sjrecall, /sjfind, /sjbrowse engine) at USER
# scope, so it's available in every project on this machine. TWO modes, chosen by what this box has:
#   • LOCAL  (the archive host): the archive is mounted (SCRUBJAY_LOCAL_CHATS) → a stdio server reads it here.
#   • REMOTE (clients): no local archive but SCRUBJAY_MCP_REMOTE points at the archive host → register
#                       `ssh <target>`; a forced command (bin/sjmcp-serve.sh) runs the server THERE
#                       and pipes MCP stdio back. Set up by bin/onboard-mcp-client.sh.
# Uses the official `claude mcp` CLI (not a hand-edit of the big ~/.claude.json) and is idempotent:
# it only (re)adds when missing or when the target changed. Best-effort — never fails the sync.
# A loud, visible skip — MCP registration silently doing nothing is exactly the onboarding
# surprise we want to avoid. Each reason says what to do about it. Returns 0 (never fails sync).
skip_mcp() { echo "  ┌─ MCP archive server NOT registered (/sjrecall, /sjfind, /sjbrowse stay inert)"; echo "  └─ reason: $1"; return 0; }

# What sjmcp is registered as (command + args, one line), or nothing. Reads the stored entry
# rather than `claude mcp get`, which health-checks the server — spawning uv, or an SSH round-trip
# to the archive host — and cost several seconds of every SessionStart. Falls back to it without jq.
_mcp_current() {
  local cfg="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
  if command -v jq >/dev/null 2>&1 && [ -f "$cfg" ]; then
    jq -r '.mcpServers.sjmcp // empty | [.command] + (.args // []) | join(" ")' "$cfg" 2>/dev/null
  else
    claude mcp get sjmcp 2>/dev/null
  fi
}

_mcp_add_local() {  # _mcp_add_local <chats> <server.py>
  local chats="$1" server="$2"
  local cur; cur="$(_mcp_current)"
  if [ -n "$cur" ]; then
    case "$cur" in
      *"$server"*) echo "  ok    mcp sjmcp (local)"; return 0 ;;   # already points at our server
    esac
    claude mcp remove sjmcp -s user >/dev/null 2>&1 || claude mcp remove sjmcp >/dev/null 2>&1 || true
  fi
  if claude mcp add -s user sjmcp \
       -e SCRUBJAY_LOCAL_CHATS="$chats" \
       -e SCRUBJAY_MEMORY="$(sj_memory)" \
       -e SCRUBJAY_DATA="$DATA" \
       -- uv run --script "$server" >/dev/null 2>&1; then
    echo "  add   mcp sjmcp (local, user scope)"
  else
    echo "  WARN  mcp sjmcp registration failed (run: claude mcp add … by hand)"
  fi
}

_mcp_add_remote() {  # _mcp_add_remote <ssh-target>   (forced command on the far end runs the server)
  local target="$1"
  local cur; cur="$(_mcp_current)"
  if [ -n "$cur" ]; then
    case "$cur" in
      *"ssh"*"$target"*) echo "  ok    mcp sjmcp (remote → $target)"; return 0 ;;
    esac
    claude mcp remove sjmcp -s user >/dev/null 2>&1 || claude mcp remove sjmcp >/dev/null 2>&1 || true
  fi
  # No -e env: the far-end forced command (sjmcp-serve.sh) supplies the archive pointers. BatchMode
  # so a missing/uninstalled key fails fast instead of hanging the MCP transport on a prompt.
  if claude mcp add -s user sjmcp \
       -- ssh -T -o BatchMode=yes -o ConnectTimeout=10 "$target" >/dev/null 2>&1; then
    echo "  add   mcp sjmcp (remote → ssh $target)"
  else
    echo "  WARN  mcp sjmcp remote registration failed (run: claude mcp add … by hand)"
  fi
}

register_mcp() {
  command -v claude >/dev/null 2>&1 || { skip_mcp "no 'claude' CLI on PATH — install Claude Code, then rerun bin/claude-sync.sh"; return 0; }
  sj_load_config
  local chats="${SCRUBJAY_LOCAL_CHATS:-}" server="$APP/mcp/sjmcp_server.py" remote="${SCRUBJAY_MCP_REMOTE:-}"
  # git backend: the scrubjay-chats clone IS the local archive — ship-transcript.sh writes the same
  # <host>/{readable,plans,…} tree into it that a NAS archive holds. Point the local stdio server at
  # the clone so the GitHub path gets in-session recall with no NAS or SSH. (sync-session.sh pulls
  # the clone at SessionStart so it spans every machine's sessions, not just this one's.)
  if [ -z "$chats" ] && [ -z "$remote" ] && [ "${SCRUBJAY_TRANSCRIPT_BACKEND:-}" = git ]; then
    local clone; clone="$(sj_chats)"
    [ -n "$clone" ] && [ -d "$clone/.git" ] && chats="$clone"
  fi
  if [ -n "$chats" ] && [ -d "$chats" ]; then
    # LOCAL: the archive lives here (the archive host). The stdio server runs in-process via uv.
    command -v uv >/dev/null 2>&1 || { skip_mcp "no 'uv' runtime on PATH — install uv (curl -LsSf https://astral.sh/uv/install.sh | sh), reopen shell, rerun bin/claude-sync.sh"; return 0; }
    [ -f "$server" ] || { skip_mcp "server file missing: $server"; return 0; }
    _mcp_add_local "$chats" "$server"
  elif [ -n "$remote" ]; then
    # REMOTE: no archive here → reach the archive host over SSH (uv runs THERE, not on this client).
    command -v ssh >/dev/null 2>&1 || { skip_mcp "no 'ssh' to reach the remote archive host ($remote)"; return 0; }
    _mcp_add_remote "$remote"
  else
    skip_mcp "no local archive (SCRUBJAY_LOCAL_CHATS) and no remote (SCRUBJAY_MCP_REMOTE) — on a client, run bin/onboard-mcp-client.sh to reach the archive host's server"
  fi
}

echo "symlinking scopes:"
link "$DATA/claude-md/CLAUDE.md" "$CLAUDE_DIR/CLAUDE.md"
link "$DATA/claude-md/agents"    "$CLAUDE_DIR/agents"
link "$APP/hooks"                "$CLAUDE_DIR/hooks"
# `art` (bin/sj-art.py): show an image, PDF, SVG, Markdown or CSV right in the terminal. Linked only
# where ~/.local/bin already exists; a real `art` of the user's own there is left alone (SKIP).
[ -d "$HOME/.local/bin" ] && link "$APP/bin/sj-art.py" "$HOME/.local/bin/art"
# commands: app ships the generic /dc* family, data adds personal ones (data wins on clash)
link_files "$CLAUDE_DIR/commands" "app + data commands" "$APP/commands" "$DATA/claude-md/commands"

# skills: <name>/SKILL.md + whatever it bundles. Claude Code merged custom commands INTO skills, so
# this is where new work gets authored — an unsynced skills dir is the same drift the commands link
# was added to stop. Cross-harness by design: the opencode adapter links the same source into its
# own dir, so neither harness depends on the other's.
# Workflows get a generated /flow-<name> each (bin/sj-job.sh skills), machine-local; data wins a clash.
FLOWS="$(sj_progress_dir)/skills"
bash "$APP/bin/sj-job.sh" skills "$FLOWS" >/dev/null 2>&1 || true
link_dirs "$CLAUDE_DIR/skills" "data skills + workflows" "$FLOWS" "$DATA/claude-md/skills"

# output styles: plain .md files, the same per-file shape as commands.
link_files "$CLAUDE_DIR/output-styles" "data output styles" "$DATA/claude-md/output-styles"

# shared cross-harness instructions. Claude Code reads CLAUDE.md, NOT AGENTS.md — the convention is
# opencode's (and codex's), and at user scope Claude implements nothing equivalent. A USER-LEVEL
# RULE is the mechanism that does apply: ~/.claude/rules/ loads on every session in every project,
# and the rules dir follows symlinks. So the file that claims to be shared actually is, without
# scrubjay having to edit the CLAUDE.md the user authored.
if [ -f "$DATA/shared/AGENTS.md" ]; then
  mkdir -p "$CLAUDE_DIR/rules"
  link "$DATA/shared/AGENTS.md" "$CLAUDE_DIR/rules/shared-agents.md"
fi

# plugins: share *which marketplaces are registered* (the rest of plugins/ is re-fetchable cache,
# so it stays machine-local). The file is symlinked into the data repo like the other config; if
# the harness rewrites it in place we adopt the new content into the repo before re-linking.
PLUG_SRC="$DATA/claude-md/plugins/known_marketplaces.json"
PLUG_DST="$CLAUDE_DIR/plugins/known_marketplaces.json"
if [ -e "$PLUG_DST" ] && [ ! -L "$PLUG_DST" ]; then
  mkdir -p "$(dirname "$PLUG_SRC")"; cp -f "$PLUG_DST" "$PLUG_SRC"; rm -f "$PLUG_DST"
fi
[ -d "$CLAUDE_DIR/plugins" ] && link "$PLUG_SRC" "$PLUG_DST"
# The clean filter below keeps `lastUpdated` out of commits, so a checkout has none — and Claude Code
# refuses a marketplace entry without one ("configuration file is corrupted"), failing every
# /plugin command. Restore a placeholder in the working copy only: the filter strips it again, so
# the repo is unchanged, and the old date just makes Claude Code refresh and write the real one.
if [ -f "$PLUG_SRC" ] && command -v jq >/dev/null 2>&1 \
   && jq -e 'type == "object" and ([.[] | objects | select(has("lastUpdated") | not)] | length > 0)' \
        "$PLUG_SRC" >/dev/null 2>&1; then
  plug_tmp="$(mktemp)" && jq 'map_values(if type == "object" then .lastUpdated //= "1970-01-01T00:00:00.000Z" else . end)' \
    "$PLUG_SRC" > "$plug_tmp" && cat "$plug_tmp" > "$PLUG_SRC"
  rm -f "${plug_tmp:-}"
fi

# Register the clean filter that <data>/.gitattributes references for known_marketplaces.json,
# so the harness's per-machine `lastUpdated` timestamp never reaches a commit and the file stays
# byte-identical across machines (git won't auto-enable a filter from a cloned .gitattributes —
# it must be set in each repo's config). Idempotent; jq is already a hard dependency, and `cat`
# is a safe identity fallback if it's somehow missing.
if command -v jq >/dev/null 2>&1; then
  git -C "$DATA" config filter.sjstripvolatile.clean "jq -S 'del(.. | .lastUpdated?)'"
else
  git -C "$DATA" config filter.sjstripvolatile.clean cat
fi
git -C "$DATA" config filter.sjstripvolatile.smudge cat

echo "merging settings:"
BASE="$DATA/settings/settings.base.json"
OVER="$HOSTDIR/claude/settings.json"
OUT="$CLAUDE_DIR/settings.json"
[ -f "$OVER" ] && OVERJSON="$(cat "$OVER")" || OVERJSON='{}'
# Plugins installed here (`claude plugin install` writes enabledPlugins and extraKnownMarketplaces
# into this file) survive the rebuild; the data repo still wins where it names the same plugin.
KEEPJSON='{}'
[ -f "$OUT" ] && KEEPJSON="$(jq -c '{enabledPlugins, extraKnownMarketplaces} | with_entries(select(.value | type == "object"))' "$OUT" 2>/dev/null)" || KEEPJSON='{}'
[ -n "$KEEPJSON" ] || KEEPJSON='{}'
tmp="$(mktemp)"
jq -n --argjson keep "$KEEPJSON" --argjson base "$(cat "$BASE")" --argjson host "$OVERJSON" --arg turn "$(sj_load_config; printf %s "${SCRUBJAY_TURN_PUBLISH:-1}")" '
  ($keep * ($base * $host))
  | .permissions.allow = (($base.permissions.allow // []) + ($host.permissions.allow // []) | unique)
  | .permissions.deny  = (($base.permissions.deny  // []) + ($host.permissions.deny  // []) | unique)
  # Publish after every turn, not only at session end (hooks/log-session.sh): the app registers it
  # rather than the data repo, so a data repo seeded before it existed gets it too. Once; a data repo
  # that registers log-session.sh on Stop itself keeps its own. SCRUBJAY_TURN_PUBLISH=0 opts out.
  | if $turn != "1" or ([.hooks.Stop[]?.hooks[]?.command] | map(test("log-session")) | any) then .
    else .hooks.Stop = ((.hooks.Stop // []) + [{hooks: [{type: "command", command: "\"$HOME/.claude/hooks/log-session.sh\""}]}])
    end
  # A turn beginning, on the session lease (bin/sj-live.sh): what tells a session killed mid-turn
  # from one closed at rest. Async, so it never holds a prompt up.
  | if ([.hooks.UserPromptSubmit[]?.hooks[]?.command] | map(test("live-session")) | any) then .
    else .hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + [{hooks: [{type: "command", command: "\"$HOME/.claude/hooks/live-session.sh\"", async: true}]}])
    end
  # A prompt that mentions a screenshot (hooks/shots-hint.sh): the paths of the newest go in as context,
  # so the agent opens the right file at once. Not async: the context is its output. One pattern
  # match and no output for any other prompt.
  | if ([.hooks.UserPromptSubmit[]?.hooks[]?.command] | map(test("shots-hint")) | any) then .
    else .hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + [{hooks: [{type: "command", command: "\"$HOME/.claude/hooks/shots-hint.sh\""}]}])
    end
  # A resume while the same conversation still runs in another process (hooks/dupe-guard.sh): the
  # human and the model hear it at once, before the two copies diverge. Not async: its JSON output is
  # the message. Fast (a registry read, one tmux call) and silent when there is no other copy.
  | if ([.hooks.SessionStart[]?.hooks[]?.command] | map(test("dupe-guard")) | any) then .
    else .hooks.SessionStart = ((.hooks.SessionStart // []) + [{hooks: [{type: "command", command: "\"$HOME/.claude/hooks/dupe-guard.sh\""}]}])
    end
  # A task agent pushing (hooks/push-guard.sh): only to a branch `sj ctl claim` gives it. Not async: a
  # deny is its output. Silent and quick for any command without "push" or "merge", and outside tasks.
  | if ([.hooks.PreToolUse[]?.hooks[]?.command] | map(test("push-guard")) | any) then .
    else .hooks.PreToolUse = ((.hooks.PreToolUse // []) + [{matcher: "Bash", hooks: [{type: "command", command: "\"$HOME/.claude/hooks/push-guard.sh\""}]}])
    end
  # The agent stopping at a permission prompt: the lease says waiting, and bin/sj-notify.sh can ring.
  # Async and silent, so it never answers the prompt itself.
  | if ([.hooks.PermissionRequest[]?.hooks[]?.command] | map(test("live-session")) | any) then .
    else .hooks.PermissionRequest = ((.hooks.PermissionRequest // []) + [{hooks: [{type: "command", command: "\"$HOME/.claude/hooks/live-session.sh\"", async: true}]}])
    end
' > "$tmp"
if [ -f "$OUT" ] && [ ! -L "$OUT" ] && ! cmp -s "$tmp" "$OUT"; then
  cp "$OUT" "$OUT.bak.$(date +%s)"; echo "  bak   $(sj_pretty_path "$OUT")"
fi
if [ -f "$OUT" ] && cmp -s "$tmp" "$OUT"; then echo "  ok    (unchanged)"; rm -f "$tmp"
else mv "$tmp" "$OUT"; echo "  wrote $(sj_pretty_path "$OUT")"; fi

# Per-project memory: Claude auto-reads/writes ~/.claude/projects/<project>/memory/. We point each
# at the SHARED, cross-machine memory clone (<mem>/<project>/) — its own git repo self-hosted on the
# NAS over WireGuard (sj_memory_remote), so the sensitive paths in memory sync between machines
# WITHOUT touching GitHub. Shared (not per-host) so the same project recalls memory written anywhere.
MEM="$(sj_memory)"
mkdir -p "$MEM" 2>/dev/null || true

# One-time migration: older versions kept memory in the data repo at <data>/memory/<host>/<project>/
# (per-host, on GitHub). Move that content into the shared clone before re-linking, never clobbering.
OLD="$DATA/memory/$HOST"
if [ -d "$OLD" ]; then
  echo "migrating legacy memory  ($(sj_pretty_path "$OLD") -> $(sj_pretty_path "$MEM")):"
  for od in "$OLD"/*/; do
    [ -d "$od" ] || continue
    proj="$(basename "$od")"; mkdir -p "$MEM/$proj"
    ( shopt -s dotglob nullglob
      for f in "$od"*; do [ -e "$MEM/$proj/$(basename "$f")" ] || cp -a "$f" "$MEM/$proj/"; done )
  done
fi

echo "linking per-project memory  (<mem>/<project>):"
if [ -d "$CLAUDE_DIR/projects" ]; then
  linked=0
  for projdir in "$CLAUDE_DIR/projects"/*/; do
    [ -d "$projdir" ] || continue                  # nullglob guard (literal path if no match)
    link_memory "$MEM/$(basename "$projdir")" "${projdir%/}/memory"
    linked=1
  done
  [ "$linked" = 1 ] || echo "  (no project dirs yet)"
else
  echo "  (no ~/.claude/projects yet)"
fi

echo "registering MCP archive server:"
register_mcp

echo "done. (templates/ is pull-on-demand; memory/ rides its own NAS git repo — see README)"
