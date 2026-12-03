#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Interactive onboarding for a new machine. Condenses the README "Onboard a new machine"
# steps into one guided run:
#   - check deps (git, jq) and Claude Code — offer to install Claude if missing
#   - detect which coding harnesses are installed (Claude Code / opencode / codex) and record
#     which ones to sync config into (SCRUBJAY_HARNESSES)
#   - clone the sibling data repos (scrubjay-data, and scrubjay-chats only for the git backend)
#   - write ~/.config/scrubjay/{config,host}
#   - register the host + apply config into ~/.claude
#   - for the rsync-wg (P2P) backend: optionally generate a dedicated relay SSH key,
#     add the `scrubjay-receiver` ssh-alias, and print the receiver authorized_keys line
#   - set up cross-machine memory (self-hosted NAS git repo) via onboard-memory.sh
#   - offer the shell integration (`claude resume <sid>` from any machine) via sj-shell-install.sh
#
# Re-runnable: skips anything already in place. Prompts have sensible defaults; any value
# can be preset via its env var (SCRUBJAY_HOST, SCRUBJAY_BACKEND, …) to run unattended.
set -uo pipefail

APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"   # sj_version / sj_is_clone (function definitions only; no side effects)

# ---- pretty output + prompt helpers ---------------------------------------------------
info() { printf '\033[1;34m›\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

ask() {  # ask VARNAME "prompt" "default"   (keeps an existing env value; falls back to default)
  local __var="$1" __prompt="$2" __def="${3:-}" __cur="" __ans="" __disp=""
  eval "__cur=\${$__var:-}"
  if [ -n "$__cur" ]; then printf -v "$__var" '%s' "$__cur"; return 0; fi
  __disp="$(sj_pretty_path "$__def")"    # display only — the real (unabridged) default still wins on empty input
  if [ -t 0 ]; then read -r -p "  $__prompt [${__disp}]: " __ans || __ans=""; fi
  [ -n "$__ans" ] || __ans="$__def"
  printf -v "$__var" '%s' "$__ans"
}
confirm() {  # confirm "prompt" "Y"|"N"
  local __p="$1" __d="${2:-Y}" __a=""
  if [ ! -t 0 ]; then [ "$__d" = "Y" ]; return; fi
  read -r -p "  $__p $([ "$__d" = Y ] && echo '[Y/n]' || echo '[y/N]') " __a || __a=""
  __a="${__a:-$__d}"; case "$__a" in [Yy]*) return 0;; *) return 1;; esac
}

case "${1:-}" in
  -h|--help)    awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "${BASH_SOURCE[0]}"; exit 0;;
  -v|--version) echo "scrubjay $(sj_version)"; exit 0;;
esac

echo; info "scrubjay onboarding  (app: $(sj_pretty_path "$APP"), version: $(sj_version))"

# ---- 1) dependencies ------------------------------------------------------------------
have git || die "git not found — install it first (e.g. sudo apt install git)."
have jq  || die "jq not found — install it first (e.g. sudo apt install jq)."
# `have` (PATH-only) can't tell "not installed" from "installed but this shell's PATH doesn't
# include it" — e.g. the official installer's default ~/.local/bin isn't on PATH in a fresh
# zsh setup. Check the installer's known locations before concluding it's missing.
CLAUDE_BIN=""
if have claude; then CLAUDE_BIN="$(command -v claude)"
else
  for _c in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude"; do
    [ -x "$_c" ] && CLAUDE_BIN="$_c" && break
  done
fi
if [ -n "$CLAUDE_BIN" ]; then
  ok "Claude Code present ($(sj_pretty_path "$CLAUDE_BIN"))"
  CLAUDE_BINDIR="$(dirname "$CLAUDE_BIN")"
  case ":$PATH:" in
    *":$CLAUDE_BINDIR:"*) ;;
    *) warn "found at $(sj_pretty_path "$CLAUDE_BIN") but $(sj_pretty_path "$CLAUDE_BINDIR") isn't on PATH for this shell — add it to your shell rc." ;;
  esac
else
  warn "Claude Code ('claude') not found."
  if confirm "Install it now via the official installer?" Y; then
    curl -fsSL https://claude.ai/install.sh | bash \
      && ok "Claude installed (you may need to reopen your shell so 'claude' is on PATH)" \
      || warn "Claude install reported an error — continuing; install it manually later."
  fi
fi
# uv runs the sjmcp archive server (mcp/sjmcp_server.py via `uv run --script`). Only the box that
# serves the archive strictly needs it, but check+offer here so claude-sync can wire MCP in one go.
if have uv; then ok "uv present ($(command -v uv))"
else
  warn "uv not found — the sjmcp MCP server (/sjrecall, /sjfind, /sjbrowse) won't register without it."
  if confirm "Install it now via the official installer?" Y; then
    curl -LsSf https://astral.sh/uv/install.sh | sh \
      && ok "uv installed (you may need to reopen your shell so 'uv' is on PATH)" \
      || warn "uv install reported an error — continuing; install it manually later."
  fi
fi

# ---- 1c) which coding harnesses this machine syncs config into ------------------------
# scrubjay is not Claude-only. Detect the agents actually installed here — each adapter's
# sjh_present (PATH-based) — and default to syncing your config into all of them, so a machine
# with opencode gets your settings/instructions/agents/commands there with no extra step. Narrow
# it at the prompt, or preset SCRUBJAY_HARNESSES=... (space-separated) to run unattended.
if [ -z "${SCRUBJAY_HARNESSES:-}" ]; then
  detected=""
  for _h in $(sj_known_harnesses); do
    sj_adapter_call "$_h" sjh_present 2>/dev/null && detected="${detected:+$detected }$_h"
  done
  [ -n "$detected" ] || detected="claude"          # nothing on PATH yet → the reference harness
  [ "$detected" = "claude" ] || info "harnesses detected on PATH: $detected"
  ask SCRUBJAY_HARNESSES "coding harnesses to sync config into (space-separated)" "$detected"
fi
export SCRUBJAY_HARNESSES
ok "harnesses: $SCRUBJAY_HARNESSES"

# ---- 2) where the repos live + who owns YOUR private data repos -----------------------
# Deliberately NOT inferred from this clone's origin. The app repo is public and you may run it
# straight from upstream; your content lives in private repos under your OWN account. Keeping the
# two apart is what makes forking unnecessary (and stops a fresh clone from reaching for the
# maintainer's private repos). sj-bootstrap.sh creates + seeds them.
sj_is_clone || warn "this app dir has no .git — self-update won't work; install via 'git clone', not a source tarball."
DEFAULT_OWNER="${SCRUBJAY_OWNER:-$(command -v gh >/dev/null 2>&1 && gh api user --jq .login 2>/dev/null)}"
ask SCRUBJAY_OWNER "GitHub account for your PRIVATE data repos" "${DEFAULT_OWNER:-}"
[ -n "$SCRUBJAY_OWNER" ] || die "no GitHub account given — set SCRUBJAY_OWNER=<your-gh-user>"
export SCRUBJAY_OWNER
ok "private repos owner: $SCRUBJAY_OWNER"

DEFAULT_BASE="$(dirname "$APP")"                # siblings of the app clone
ask BASE "clone base dir for the data repos" "$DEFAULT_BASE"
ask SCRUBJAY_HOST "stable host name" "$(hostname -s 2>/dev/null || echo host)"
HOST="$SCRUBJAY_HOST"
DATA_DIR="$BASE/scrubjay-data"
CHATS_DIR="$BASE/scrubjay-chats"

# ---- 3) backend choice ----------------------------------------------------------------
if [ -z "${SCRUBJAY_BACKEND:-}" ]; then
  echo; info "Session-relay backend — where each session's records go (pick one):"
  echo "    1) rsync-wg  peer-to-peer to your own NAS over WireGuard — records stay off third parties; needs a NAS"
  echo "    2) local     the archive is a directory this box writes straight into, no network hop —"
  echo "                 a NAS share mounted here, or this box's own disk (then THIS box is the store)"
  echo "    3) git       push to a private scrubjay-chats repo on GitHub — no NAS or WireGuard to run"
  echo "    4) off       don't ship sessions"
  ask BACKEND_CHOICE "choose 1-4" ""
  case "$BACKEND_CHOICE" in
    1) SCRUBJAY_BACKEND=rsync-wg;; 2) SCRUBJAY_BACKEND=local;;
    3) SCRUBJAY_BACKEND=git;;      4) SCRUBJAY_BACKEND=off;;
    "") die "no backend chosen — pick 1-4, or preset SCRUBJAY_BACKEND (rsync-wg|local|git|off)";;
    *)  die "invalid choice '$BACKEND_CHOICE'";;
  esac
fi
BACKEND="$SCRUBJAY_BACKEND"
ok "backend: $BACKEND"

# backend-specific settings
# The answers below are prompted with `ask`, which keeps a value already in the environment — that
# is how the documented presets (RECV_USER=… RECV_HOST=… bin/onboard.sh, and /sjonboard driving it
# unattended) reach the prompts. So only DEFAULT them to empty here; assigning "" would wipe every
# preset and silently onboard against the built-in defaults (wrong receiver user, wrong root).
# WG_TARGET and GEN_KEY are derived, never preset, so they do start clean.
WG_TARGET=""; GEN_KEY=0
WG_KEY="${WG_KEY:-}"; LOCAL_CHATS="${LOCAL_CHATS:-}"
RECV_HOST="${RECV_HOST:-}"; RECV_USER="${RECV_USER:-}"; RECV_PORT="${RECV_PORT:-}"; RECV_PATH="${RECV_PATH:-}"
case "$BACKEND" in
  rsync-wg)
    # The receiver is a role, not a prerequisite you must have solved elsewhere: bin/onboard-receiver.sh
    # provisions that box (archive root, per-role authorized_keys, dependency report) and prints the
    # privileged leftovers rather than applying them. Say so here — asking for a "receiver rrsync root"
    # implies the box is already set up, which is how testers concluded scrubjay didn't cover it.
    info "This needs an archive host. If you haven't set one up: clone scrubjay on that box and run"
    info "bin/onboard-receiver.sh there — it provisions it and prints the root-level steps for you."
    ask RECV_USER "receiver SSH user" "scrubjay-rx"
    ask RECV_HOST "receiver host/IP (reachable over WG/LAN)" "192.168.1.10"
    ask RECV_PORT "receiver SSH port" "22"
    ask RECV_PATH "receiver rrsync root (its authorized_keys -wo dir)" "/srv/scrubjay-chats"
    ask WG_KEY "relay SSH key path" "$HOME/.ssh/scrubjay_transcripts_ed25519"
    # ssh destination ONLY — no remote path. rrsync pins the root; paths are relative to it.
    WG_TARGET="$RECV_USER@scrubjay-receiver"              # alias resolved via ~/.ssh/config
    [ -f "$WG_KEY" ] || confirm "generate the dedicated relay SSH key now?" Y && GEN_KEY=1
    ;;
  local)
    # If the NAS share details are given (or the user opts in), provision + verify the mount via
    # sj-mount.sh (which creates <mountpoint>/<storage-dir> and prints it); otherwise assume the
    # box already has a writable archive dir (a mount, or plain local disk) and just take the path.
    # The prompt says "mount an existing share", not "set up a NAS" — testers read the old wording as
    # scrubjay offering to install one. For an unattended run, preset
    # SCRUBJAY_NAS_SERVER (+ SCRUBJAY_ASSUME_YES=1 so it installs the mount without prompting).
    # The share is usually not scrubjay's alone, so the archive directory is named, not assumed.
    if [ -n "${SCRUBJAY_NAS_SERVER:-}" ] \
       || { echo; info "The archive needs a writable directory on this box. If one already exists" \
                       "(a mounted share, or just a local path), answer no to the next question."; \
            confirm "mount a share your NAS already serves? (this does NOT set up a NAS)" N; }; then
      ask SCRUBJAY_NAS_PROTO      "protocol that share is served over (nfs|cifs)" "nfs"
      ask SCRUBJAY_NAS_SERVER     "NAS host/IP"                   ""
      ask SCRUBJAY_NAS_EXPORT     "export/share path on the NAS"  "/export/scrubjay"
      ask SCRUBJAY_NAS_MOUNTPOINT "local mountpoint"              "/mnt/nas1"
      ask SCRUBJAY_STORAGE_DIR    "archive dir name on the share" "scrubjay-storage"
      export SCRUBJAY_NAS_PROTO SCRUBJAY_NAS_SERVER SCRUBJAY_NAS_EXPORT SCRUBJAY_NAS_MOUNTPOINT \
             SCRUBJAY_STORAGE_DIR
      LOCAL_CHATS="$("$APP/bin/sj-mount.sh")" \
        || die "NAS mount setup failed — mount it by hand, then re-run bin/onboard.sh."
    else
      ask LOCAL_CHATS "archive dir (existing mount, or a path on this box's disk)" \
        "/mnt/nas1/${SCRUBJAY_STORAGE_DIR:-scrubjay-storage}"
    fi
    ;;
esac

# ---- 4) create, seed + clone the private sibling repos --------------------------------
# sj-bootstrap.sh creates them under $SCRUBJAY_OWNER if they don't exist yet (via `gh`), clones
# them, and seeds a fresh scrubjay-data from skeleton/data — claude-sync.sh hard-requires
# settings/settings.base.json, and that file is where the SessionStart/SessionEnd hooks live.
mkdir -p "$BASE"
SCRUBJAY_BACKEND="$BACKEND" BASE="$BASE" "$APP/bin/sj-bootstrap.sh" \
  || die "bootstrap failed — create the private repo(s) it named, then re-run bin/onboard.sh"

# ---- 5) write the machine-local pointer ----------------------------------------------
CFGDIR="$HOME/.config/scrubjay"; CFG="$CFGDIR/config"; mkdir -p "$CFGDIR"
if [ -f "$CFG" ] && ! confirm "overwrite existing $CFG?" N; then
  warn "keeping existing $CFG (review it matches the choices above)"
else
  [ -f "$CFG" ] && cp "$CFG" "$CFG.bak.$(date +%s)"
  {
    echo ": \"\${SCRUBJAY_DATA:=$DATA_DIR}\""
    echo ": \"\${SCRUBJAY_CHATS:=$CHATS_DIR}\""
    echo ": \"\${SCRUBJAY_HARNESSES:=$SCRUBJAY_HARNESSES}\""
    echo ": \"\${SCRUBJAY_TRANSCRIPT_BACKEND:=$BACKEND}\""
    [ "$BACKEND" = local ]    && echo ": \"\${SCRUBJAY_LOCAL_CHATS:=$LOCAL_CHATS}\""
    [ "$BACKEND" = rsync-wg ] && { echo ": \"\${SCRUBJAY_WG_TARGET:=$WG_TARGET}\""
                                   echo ": \"\${SCRUBJAY_WG_SSHKEY:=$WG_KEY}\""; }
  } > "$CFG"
  ok "wrote $(sj_pretty_path "$CFG")"
fi

# ---- 6) generate relay key + ssh alias (rsync-wg) ------------------------------------
if [ "$GEN_KEY" = 1 ]; then
  mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
  if [ -f "$WG_KEY" ]; then ok "relay key already exists ($(sj_pretty_path "$WG_KEY"))"
  else ssh-keygen -t ed25519 -N "" -f "$WG_KEY" -C "$HOST transcripts" && ok "generated $(sj_pretty_path "$WG_KEY")"; fi
  SSHCFG="$HOME/.ssh/config"; touch "$SSHCFG"; chmod 600 "$SSHCFG"
  if grep -qE '^[Hh]ost[[:space:]]+scrubjay-receiver$' "$SSHCFG"; then
    ok "ssh alias 'scrubjay-receiver' already present"
  else
    { echo; echo "Host scrubjay-receiver"; echo "    HostName $RECV_HOST"
      echo "    Port $RECV_PORT"; echo "    User $RECV_USER"
      echo "    IdentityFile $WG_KEY"; } >> "$SSHCFG"
    ok "added ssh alias 'scrubjay-receiver' → $RECV_USER@$RECV_HOST:$RECV_PORT"
  fi
fi

# ---- 7) register host + apply config into every selected harness ----------------------
# sync-config.sh walks $SCRUBJAY_HARNESSES and runs each adapter's apply (claude-sync.sh for
# Claude, the opencode.json/agents/commands merge for opencode). The Claude host dir is a
# hard requirement of claude-sync.sh, so register it only when Claude is actually selected.
export CLAUDE_HOST="$HOST"
info "registering host '$HOST' and applying config into: $SCRUBJAY_HARNESSES …"
case " $SCRUBJAY_HARNESSES " in
  *" claude "*) "$APP/bin/claude-register-host.sh" --host "$HOST" || die "host registration failed" ;;
esac
"$APP/bin/sync-config.sh" --host "$HOST" || die "sync-config failed"

# ---- 7b) cross-machine memory ---------------------------------------------------------
# Its own git repo, hosted the same way you host transcripts: self-hosted on the NAS for the
# local/rsync-wg backends (never leaves your hardware); a private GitHub repo for the git backend
# (simpler wiring, but stores your memory's real filesystem paths off your hardware). onboard-memory.sh
# surfaces that trade-off and derives the GitHub repo from your owner for the git backend.
if [ "$BACKEND" = git ]; then mem_where="a private GitHub repo (holds real filesystem paths — see the privacy note)"
else mem_where="its own self-hosted NAS git repo"; fi
if confirm "set up cross-machine memory ($mem_where)?" Y; then
  MEM_RECV_HOST="${RECV_HOST:-}" MEM_RECV_PORT="${RECV_PORT:-22}" \
    "$APP/bin/onboard-memory.sh" || warn "memory onboarding had issues — see docs/memory-sync.md"
fi

# ---- 7c) MCP remote: a client with no local archive queries the archive host over SSH -
# (On a 'local' backend the box HAS the archive — claude-sync already registered MCP locally.)
if [ "$BACKEND" != local ]; then
  if confirm "set up archive querying over MCP (/sjrecall, /sjfind, /sjbrowse against the archive host)?" Y; then
    ask MCP_USER "owner account ON THE ARCHIVE HOST (the one with uv + the scrubjay clone)" "${MCP_USER:-$USER}"
    MCP_USER="$MCP_USER" MCP_RECV_HOST="${RECV_HOST:-}" MCP_RECV_PORT="${RECV_PORT:-22}" \
      "$APP/bin/onboard-mcp-client.sh" || warn "MCP-client onboarding had issues — see the README 'Query the archive (MCP)' section"
  fi
fi

# ---- 7d) shell integration: `claude resume <sid>` for a session from any machine -------
# One marked block in ~/.bashrc / ~/.zshrc that sources bin/sj-shell.sh through ~/.claude/hooks, so
# later app updates arrive with no further rc edit. It edits a file you own, so it is asked; preset
# SCRUBJAY_SHELL_HOOK=1 (or 0) to answer it unattended.
case " $SCRUBJAY_HARNESSES " in
  *" claude "*)
    case "${SCRUBJAY_SHELL_HOOK:-}" in
      1) _shell_hook=1 ;;
      0) _shell_hook=0 ;;
      *) if confirm "add 'claude resume <sid>' (resume a session from ANY machine) to your shell rc?" Y
         then _shell_hook=1; else _shell_hook=0; fi ;;
    esac
    if [ "$_shell_hook" = 1 ]; then
      "$APP/bin/sj-shell-install.sh" || warn "shell integration not installed — later: bash $APP/bin/sj-shell-install.sh"
    else
      info "Skipped. Later:  bash $APP/bin/sj-shell-install.sh"
    fi
    # The Claude Code mod (mods/scrubjay-ui): /sj* commands in blue, a row per archive lookup, live
    # sync steps. Only README mentioned it, so new machines went without it. Needs the `claude`
    # CLI; skipped silently when it is absent or the plugin is already there. Preset
    # SCRUBJAY_UI_PLUGIN=1 (or 0) to answer it unattended.
    if have claude && ! claude plugin list 2>/dev/null | grep -q 'scrubjay-ui@scrubjay'; then
      case "${SCRUBJAY_UI_PLUGIN:-}" in
        1) _ui=1 ;;
        0) _ui=0 ;;
        *) if confirm "install the Claude Code UI mod (scrubjay commands and lookups shown in Claude Code's own interface)?" Y
           then _ui=1; else _ui=0; fi ;;
      esac
      _ui_later="claude plugin marketplace add henba1/scrubjay && claude plugin install scrubjay-ui@scrubjay"
      if [ "$_ui" = 1 ]; then
        { claude plugin marketplace list 2>/dev/null | grep -q 'scrubjay' \
            || claude plugin marketplace add henba1/scrubjay >/dev/null 2>&1; } \
          && claude plugin install scrubjay-ui@scrubjay >/dev/null 2>&1 \
          && ok "Claude Code UI mod installed (shows from the next session)" \
          || warn "UI mod not installed — later: $_ui_later"
      else
        info "Skipped. Later:  $_ui_later"
      fi
    fi ;;
esac

# ---- 7e) keep agents running when the terminal closes (tmux) -------------------------------
# Rides the shell integration: its claude/opencode/codex functions are what route a launch through
# bin/sj-keep.sh. A setting in the config, plus tmux; tmux is a distro package, so a missing one is
# reported with the install command rather than installed (that needs root). Preset SCRUBJAY_KEEP
# (ssh|always|off) to answer it unattended.
if [ "${_shell_hook:-0}" = 1 ] && [ -f "$CFG" ] && ! grep -q 'SCRUBJAY_KEEP' "$CFG"; then
  case "${SCRUBJAY_KEEP:-}" in
    ssh|always|off) _keep="$SCRUBJAY_KEEP" ;;
    *) if confirm "keep agents running when an SSH connection drops (runs them inside tmux)?" Y
       then _keep=ssh; else _keep=off; fi ;;
  esac
  if [ "$_keep" != off ]; then
    echo ": \"\${SCRUBJAY_KEEP:=$_keep}\"" >> "$CFG"
    ok "agents launched over SSH will run inside tmux (SCRUBJAY_KEEP=$_keep)"
    have tmux || warn "tmux is not installed, so until it is, agents still end with the terminal: $(sj_install_hint tmux)"
    # Kept agents nobody returns to hold memory until they are stopped: the reaper (bin/sj-reap.sh).
    if have crontab; then
      bash "$APP/bin/sj-reap.sh" install >/dev/null 2>&1 &&
        ok "stray kept agents are saved and stopped after 24 h idle (bin/sj-reap.sh, cron every 15 min)"
    else
      warn "no crontab here: stray kept agents are not reaped; run 'bin/sj-reap.sh run' from your scheduler"
    fi
  else
    info "Skipped. Later: add ': \"\${SCRUBJAY_KEEP:=ssh}\"' to $(sj_pretty_path "$CFG")"
  fi
fi

# ---- 7e') the agents' status bar in tmux ------------------------------------------------------------
# tmux/scrubjay.conf: this pane's agent and its project's other sessions, a click opens a menu to
# switch (bin/sj-status.sh). A line in ~/.tmux.conf, which is the user's: asked, never assumed.
# Preset SCRUBJAY_TMUX_BAR (on|off) to answer it unattended.
_tmux_conf="$HOME/.tmux.conf"
if have tmux && ! grep -qs 'scrubjay.conf' "$_tmux_conf"; then
  case "${SCRUBJAY_TMUX_BAR:-}" in
    on|off) _bar="$SCRUBJAY_TMUX_BAR" ;;
    *) if confirm "show the agents' status in tmux's bar (this session's project, branch, state, the related ones)?" Y
       then _bar=on; else _bar=off; fi ;;
  esac
  if [ "$_bar" = on ]; then
    # tmux expands $HOME in its config but knows no ${X:-default}: a CLAUDE_CONFIG_DIR is written out
    _bar_conf="${CLAUDE_CONFIG_DIR:-}/hooks/../tmux/scrubjay.conf"
    # shellcheck disable=SC2016  # $HOME written as it is: tmux expands it
    [ -n "${CLAUDE_CONFIG_DIR:-}" ] || _bar_conf='$HOME/.claude/hooks/../tmux/scrubjay.conf'
    printf '\n# scrubjay: the agents in the status bar (a click: switch between them, needs mouse on)\nsource-file "%s"\n' \
      "$_bar_conf" >> "$_tmux_conf"
    ok "tmux shows the agents in its bar: $(sj_pretty_path "$_tmux_conf") (reload: tmux source-file ~/.tmux.conf)"
    # The click-to-switch needs tmux's mouse mode, which is a user-wide tmux setting (it also makes
    # clicks select panes and the wheel scroll history), so it is asked for, not assumed — and a
    # printed hint alone was easy to miss, leaving a bar that ignores clicks. Preset
    # SCRUBJAY_TMUX_MOUSE (on|off) to answer it unattended.
    if ! grep -qsE '^[[:space:]]*set(-option)?[[:space:]]+(-g[[:space:]]+)?mouse[[:space:]]' "$_tmux_conf"; then
      case "${SCRUBJAY_TMUX_MOUSE:-}" in
        on|off) _mouse="$SCRUBJAY_TMUX_MOUSE" ;;
        *) if confirm "turn on tmux mouse mode, so a click on the bar switches sessions (also: click selects panes, wheel scrolls)?" Y
           then _mouse=on; else _mouse=off; fi ;;
      esac
      if [ "$_mouse" = on ]; then
        printf '# scrubjay: clicks on the status bar (needs mouse mode)\nset -g mouse on\n' >> "$_tmux_conf"
        ok "tmux mouse mode on (hold Shift to select text with the terminal's own selection)"
      else
        info "Skipped. To switch with a click later: add 'set -g mouse on' to $(sj_pretty_path "$_tmux_conf")"
      fi
    fi
  else
    info "Skipped. Later: add 'source-file \"\$HOME/.claude/hooks/../tmux/scrubjay.conf\"' to $(sj_pretty_path "$_tmux_conf")"
  fi
fi

# ---- 7f) a bell when an agent finishes a turn or asks for a permission -------------------------
# bin/sj-notify.sh, for every harness. Asked once: a config that already says either way is left
# alone. Preset SCRUBJAY_NOTIFY (on|off) to answer it unattended.
if [ -f "$CFG" ] && ! grep -q 'SCRUBJAY_NOTIFY' "$CFG"; then
  case "${SCRUBJAY_NOTIFY:-}" in
    on|off) _notify="$SCRUBJAY_NOTIFY" ;;
    *) if confirm "ring the terminal bell when an agent finishes a turn or asks for a permission?" Y
       then _notify=on; else _notify=off; fi ;;
  esac
  echo ": \"\${SCRUBJAY_NOTIFY:=$_notify}\"" >> "$CFG"
  if [ "$_notify" = on ]; then
    ok "agents ring the terminal bell when they want you (SCRUBJAY_NOTIFY=on)"
    info "The sound comes from the terminal you sit at: turn on its audible bell. A softer sound, and nvim: docs, day-to-day → Notifications"
  else
    info "No bell. Later: set SCRUBJAY_NOTIFY=on in $(sj_pretty_path "$CFG")"
  fi
fi

# ---- 7g) a push to the phone when an agent waits and nobody is attached --------------------------
# bin/sj-notify.sh setup, through the user's own ntfy server. Asked once: any SCRUBJAY_NTFY line, the
# commented example included, means it was — unless SCRUBJAY_NTFY_URL is preset and the config has no
# live URL yet, which is how an agent turns it on later. Preset SCRUBJAY_NTFY_URL to answer it
# unattended; the topic is then random (or a preset SCRUBJAY_NTFY_TOPIC). The topic is a capability
# (whoever knows it reads and publishes), so it is read without echo, passed in the environment, and
# never printed.
# shellcheck disable=SC2016  # a literal ${ in the grep pattern
if [ -f "$CFG" ] && { ! grep -q 'SCRUBJAY_NTFY' "$CFG" ||
     { [ -n "${SCRUBJAY_NTFY_URL:-}" ] && ! grep -q '^: "${SCRUBJAY_NTFY_URL:=' "$CFG"; }; }; then
  _ntfy_url="${SCRUBJAY_NTFY_URL:-}"; _ntfy_topic="${SCRUBJAY_NTFY_TOPIC:-}"
  if [ -z "$_ntfy_url" ] && [ -t 0 ] && confirm "push to your phone (ntfy) when an agent waits for you and nobody is attached?" N; then
    read -r -p "  ntfy server URL (e.g. http://192.168.1.10:8080): " _ntfy_url || _ntfy_url=""
    if [ -n "$_ntfy_url" ]; then
      read -r -s -p "  topic (hidden; Enter for a random one, which is best): " _ntfy_topic || _ntfy_topic=""; echo
    fi
  fi
  if [ -n "$_ntfy_url" ] && SCRUBJAY_NTFY_TOPIC="$_ntfy_topic" bash "$APP/bin/sj-notify.sh" setup "$_ntfy_url"; then
    ok "agents push to your phone when they wait and nobody is attached (SCRUBJAY_PUSH=detached)"
  elif ! grep -q 'SCRUBJAY_NTFY' "$CFG"; then
    # shellcheck disable=SC2016
    printf '# phone push (bin/sj-notify.sh, docs: day-to-day, Push to your phone): uncomment, with your ntfy\n# server and a topic of your own — whoever knows the topic can read and send your pushes.\n# : "${SCRUBJAY_NTFY_URL:=http://ntfy.example:8080}"\n# : "${SCRUBJAY_NTFY_TOPIC:=<a-long-random-topic>}"\n# : "${SCRUBJAY_NTFY_TOKEN:=<an ntfy access token, if the server wants one>}"\n' >> "$CFG"
    info "No phone push. Later: bash $(sj_pretty_path "$APP")/bin/sj-notify.sh setup <ntfy-url>"
  fi
fi

# ---- 7h) Claude Remote Control for kept sessions ---------------------------------------------------
# bin/sj-keep.sh adds --remote-control to a kept Claude session, and a push opens it in the Claude
# app. Asked once, and only where Claude is a harness and sessions are kept. Default no: it lets
# whoever is in the claude.ai account steer these agents. Preset SCRUBJAY_CLAUDE_RC (on|off).
if [ -f "$CFG" ] && ! grep -q 'SCRUBJAY_CLAUDE_RC' "$CFG" && grep -Eq 'SCRUBJAY_KEEP:=(ssh|always)' "$CFG" &&
   { [ -z "${SCRUBJAY_HARNESSES:-}" ] || [[ " $SCRUBJAY_HARNESSES " == *" claude "* ]]; }; then
  case "${SCRUBJAY_CLAUDE_RC:-}" in
    on|off) _rc="$SCRUBJAY_CLAUDE_RC" ;;
    *) info "Remote Control puts kept Claude sessions in the Claude app (read, answer prompts, steer)."
       info "Whoever gets into your claude.ai account can then steer them: turn on Trusted Devices there."
       if [ -t 0 ] && confirm "Remote Control for Claude sessions kept in tmux?" N; then _rc=on; else _rc=off; fi ;;
  esac
  echo ": \"\${SCRUBJAY_CLAUDE_RC:=$_rc}\"" >> "$CFG"
  if [ "$_rc" = on ]; then ok "kept Claude sessions get Remote Control (SCRUBJAY_CLAUDE_RC=on); a push opens them in the Claude app"
  else info "No Remote Control. Later: SCRUBJAY_CLAUDE_RC=on in $(sj_pretty_path "$CFG")"; fi
fi

# ---- 7i) the push's Terminal link: this host in the phone's SSH app --------------------------------
# Asked once, where the push is on. Preset SCRUBJAY_PUSH_SSH_URL to answer it unattended.
# shellcheck disable=SC2016  # a literal ${ in the grep pattern
if [ -f "$CFG" ] && grep -q '^: "${SCRUBJAY_NTFY_URL:=' "$CFG" && ! grep -q 'SCRUBJAY_PUSH_SSH_URL' "$CFG"; then
  _ssh="${SCRUBJAY_PUSH_SSH_URL:-}"
  if [ -z "$_ssh" ] && [ -t 0 ]; then
    read -r -p "  link your phone's SSH app opens for this host, e.g. ssh://$(id -un)@10.0.0.5:22 (Enter for none): " _ssh || _ssh=""
  fi
  case "$_ssh" in *[\"\'\`\$\\\ ]*) _ssh="" ;; [a-z]*://?*) ;; *) _ssh="" ;; esac
  if [ -n "$_ssh" ]; then
    echo ": \"\${SCRUBJAY_PUSH_SSH_URL:=$_ssh}\"" >> "$CFG"
    ok "a push opens this host in your SSH app; check it: bash $(sj_pretty_path "$APP")/bin/sj-notify.sh test-push"
  else
    # shellcheck disable=SC2016
    printf '# : "${SCRUBJAY_PUSH_SSH_URL:=ssh://user@host:22}"   # a push opens this host in the phone'"'"'s SSH app\n' >> "$CFG"
  fi
fi

# ---- 7j) quiet hours: no bell and no push at night ------------------------------------------------
# Asked once, where a bell or a push is on. Preset SCRUBJAY_QUIET_HOURS (e.g. 22:00-07:00) to answer it
# unattended; "none" or an empty answer leaves a commented example.
if [ -f "$CFG" ] && ! grep -q 'SCRUBJAY_QUIET_HOURS' "$CFG" &&
   grep -Eq '^: "\$\{SCRUBJAY_(NOTIFY:=on|NTFY_URL:=)' "$CFG"; then
  _quiet="${SCRUBJAY_QUIET_HOURS:-}"
  if [ -z "$_quiet" ] && [ -t 0 ]; then
    read -r -p "  quiet hours, no bell or push in them (e.g. 22:00-07:00, Enter for none): " _quiet || _quiet=""
  fi
  if [[ "$_quiet" == *-* ]] && sj_quiet_minutes "${_quiet%%-*}" >/dev/null && sj_quiet_minutes "${_quiet#*-}" >/dev/null; then
    echo ": \"\${SCRUBJAY_QUIET_HOURS:=$_quiet}\"" >> "$CFG"
    ok "quiet from ${_quiet%%-*} to ${_quiet#*-}: no bell, no push"
  else
    # shellcheck disable=SC2016
    printf '# : "${SCRUBJAY_QUIET_HOURS:=22:00-07:00}"   # no bell and no push in this window\n' >> "$CFG"
  fi
fi

# ---- 8) offer to push the new host dir------------------------------------------------
if confirm "commit + push the new hosts/$HOST entry to scrubjay-data?" Y; then
  ( cd "$DATA_DIR" && git add -A && git commit -q -m "host $HOST" \
      && { git pull --rebase -q 2>/dev/null; git push -q; } ) \
    && ok "pushed hosts/$HOST" || warn "push skipped/failed — do it manually in $(sj_pretty_path "$DATA_DIR")"
fi

# ---- 8b) archive versioning (only when THIS box holds the archive) --------------------
# The archive is copied, not committed: transcripts ride rsync precisely so they don't pay git's
# blob tax (docs/durability.md). The trade is that nothing keeps a history of them — and a re-ship
# overwrites in place, while plan mirroring uses rsync --delete. So point-in-time recovery is a
# real choice, and onboarding is the moment to make it, not something to discover after a loss.
# Kept deliberately small: detect, offer once, move on. Opt-in, and never a failure either way —
# plenty of people back the archive up by other means.
if [ "$BACKEND" = local ] && [ -n "$LOCAL_CHATS" ]; then
  # Subshell: sj-snapshot.sh defines its own info/ok/warn on stderr, which would clobber ours.
  ARCHIVE_FS="$(SCRUBJAY_SNAP_LIB=1 . "$APP/bin/sj-snapshot.sh" 2>/dev/null; sjs_detect_fs "$LOCAL_CHATS" 2>/dev/null)"
  echo
  case "$ARCHIVE_FS" in
    zfs|btrfs)
      info "Archive versioning: $LOCAL_CHATS is on $ARCHIVE_FS, so point-in-time snapshots are available."
      info "Hourly, keeping the last 48; restore prints its commands rather than running them."
      if confirm "install the snapshot timer now (needs sudo)?" N; then
        sudo "$APP/bin/sj-snapshot.sh" --schedule --path "$LOCAL_CHATS" \
          && ok "snapshot timer installed" \
          || warn "could not install the timer — run it yourself: sudo $APP/bin/sj-snapshot.sh --schedule --path $LOCAL_CHATS"
      else
        info "Skipped. Later:  sudo $APP/bin/sj-snapshot.sh --schedule --path $LOCAL_CHATS"
      fi
      ;;
    *)
      # Not a failure — just the one thing people assume and shouldn't.
      info "Archive versioning: not available here — $LOCAL_CHATS is not on zfs/btrfs, so scrubjay"
      info "keeps NO history of the archive. Fine if you back it up separately; if you want"
      info "point-in-time restore, put the archive on a btrfs subvolume or zfs dataset and run"
      info "bin/sj-snapshot.sh --schedule (see docs/durability.md)."
      ;;
  esac
fi

# ---- 9) what's left -------------------------------------------------------------------
echo; ok "onboarding complete for '$HOST' (backend: $BACKEND)"
if [ "$BACKEND" = rsync-wg ] && [ -f "$WG_KEY.pub" ]; then
  echo
  info "Final step — authorize this machine on the receiver. Copy this host's PUBLIC key over"
  info "(it is public — mail it, paste it, whatever), then run ON THE RECEIVER, in its scrubjay"
  info "clone. That script writes the forced command for you and appends safely:"
  echo
  echo "    bin/onboard-receiver.sh --authorize relay <this-host.pub>"
  echo
  info "This host's public key ($(sj_pretty_path "$WG_KEY.pub")):"
  echo
  echo "    $(cat "$WG_KEY.pub")"
  echo
  info "By hand instead — add ONE line to the receiver's ~$RECV_USER/.ssh/authorized_keys,"
  info "replacing <APP> with its scrubjay checkout path (the wrapper widens the archive to"
  info "group-read after each push):"
  echo
  echo "    command=\"<APP>/bin/sj-receive.sh $RECV_PATH\",restrict $(cat "$WG_KEY.pub")"
  echo
  info "Then verify from here:  ssh scrubjay-receiver true   (should succeed silently),"
  info "and a session-end will rsync transcripts/subagents/plans to the NAS."
  # Until that line is pasted, this host relays nothing. Record the wait so SessionStart can say
  # so — and can notice by itself once the key lands, instead of the user having to remember.
  sj_record_pending relay ssh "$WG_TARGET"
  info "(Recorded as pending — a future session will notice once the key is authorized.)"
fi

# ---- 10) prove it ---------------------------------------------------------------------
# Onboarding writes config and reports success on that basis, which is not the same as the
# machine actually working — the difference is what let a host look configured and sync nothing.
# Run the health check so the run ends on evidence rather than on intent.
#
# NOT a failure of onboarding: on the p2p backends the receiver key is deliberately not yet
# authorized at this point, so a red line here is expected and self-resolving (see step 9). Report
# it, don't exit non-zero on it.
echo
info "Verifying this machine end to end (bin/sj-doctor.sh)…"
"$APP/bin/sj-doctor.sh" || {
  echo
  info "Some checks failed — see the fix hints above. If this host is still waiting on the"
  info "receiver's authorized_keys, that is expected: a session will pick it up automatically"
  info "once the line is pasted. Re-check any time with /sjdoctor."
}
