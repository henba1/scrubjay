# AGENTS.md — guidance for coding agents in this repo

This file is for AI coding agents (Claude Code, Cursor, etc.) working in **scrubjay**.
Humans should start at [`README.md`](README.md) and the docs site.

## What this repo is

scrubjay is the **app/logic** for syncing [Claude Code](https://claude.ai/code) across
machines: a git-based config sync plus a pluggable, peer-to-peer transcript relay to the
user's own NAS. It is one of three repos — this one holds **only machinery** and is
public-safe; the user's actual content lives in two *private* sibling repos that are **not**
in this checkout:

| Repo | Role |
|---|---|
| **scrubjay** (this) | scripts, hooks, docs — the logic |
| **scrubjay-data** | `hosts/`, `settings/`, `claude-md/`, `shared/`, `opencode/`, `templates/`, `memory/`, `logs/` |
| **scrubjay-chats** | full chat transcripts (`.jsonl`), relayed off each machine |

Read [`docs/concepts.md`](docs/concepts.md) for the design (the "author-vs-record picks
git-vs-rsync; sensitive-vs-not picks NAS-vs-GitHub" model). Full docs build with MkDocs
(`docs/`, `mkdocs.yml`).

## Repo map

- `bin/` — the shell logic. Entry point for setup is `bin/onboard.sh`; `bin/sj-bootstrap.sh`
  creates + seeds the user's private repos; `bin/lib.sh` holds shared helpers;
  `bin/sync-config.sh` applies data-repo config into every harness this machine uses, via
  `bin/claude-sync.sh` for Claude Code.
- `bin/adapters/<harness>.sh` — **the harness seam.** scrubjay is not Claude-only: an adapter says
  where a coding agent keeps its config, what a session's records are, and how a session is
  resumed. `claude.sh` is the reference implementation; `opencode.sh` and `codex.sh` relay those
  harnesses' sessions into the same archive (opencode's lifecycle bridge is the plugin
  `hooks/opencode/scrubjay.js` + `publish.sh`, plus the TUI plugin `scrubjay-tui.tsx`; codex reuses the hook scripts as-is). Each brings its own readable
  renderer (`bin/render-{transcript,opencode,codex}.sh`) emitting one shared Markdown shape — that
  is what makes `/sjrecall` search across harnesses. The contract is in `bin/adapters/README.md`,
  the remaining work in `bin/adapters/ROADMAP.md`.
  Everything between the two seams — the archive layout, the `logs/` catalogue, memory, the readable
  Markdown layer, sjmcp — is harness-agnostic. Which harnesses a machine syncs is
  `SCRUBJAY_HARNESSES`; which one a hook invocation belongs to is `SCRUBJAY_HARNESS`.
- `skeleton/data/` — the seed for a fresh `scrubjay-data`. `settings/settings.base.json` is
  load-bearing: `claude-sync.sh` requires it, and it registers the SessionStart/SessionEnd hooks.
- `hooks/` — `sync-session.sh` (SessionStart), `log-session.sh` (SessionEnd, and Stop: every
  turn — `claude-sync.sh` registers that one), and
  `transports/<backend>.sh` (`git` / `rsync-wg` / `local`) — **the transport seam.** A backend
  defines `transport_ship` (write) plus `transport_resolve` / `transport_fetch` (read — used only
  by session hand-off).
- `bin/sj-reconcile.sh` — catalogues + archives sessions that ended without the session-end hook
  firing (crash, closed terminal, power cut). Run from SessionStart, bounded; `--all` sweeps the
  back catalogue. `sj_log_row` in `bin/lib.sh` is the single writer of the catalogue line, shared
  with `hooks/log-session.sh`.
- `bin/sj-resume.sh` — cross-machine session hand-off: stage another host's archived transcript into
  this machine's `~/.claude/projects/` so `claude --resume` continues it. See `docs/handoff.md`.
  `bin/sj-shell.sh` (sourced from the user's rc, installed by `bin/sj-shell-install.sh`) wraps the
  `claude` command so `claude resume <sid>` does that hand-off from a terminal, via
  `bin/sj-claude-resume.sh`. It also routes interactive `claude`/`opencode`/`codex` launches through
  `bin/sj-keep.sh`, which runs them inside tmux when `SCRUBJAY_KEEP` says so, so a closed terminal
  detaches the agent instead of killing it. Tests: `tests/test_keep.sh`.
- `bin/sj-art.py` — `art FILE`: an image, SVG, PDF, Markdown (with its images) or CSV shown right in the
  terminal (chafa; Kitty graphics where the terminal draws them, e.g. Herdr), so an artefact on another
  machine shows in that machine's pane with no file copy. `bin/claude-sync.sh` links it as
  `~/.local/bin/art`. Tests: `tests/test_art.sh`.
- `bin/sj-shots.sh` (`sj shots`) — the newest screenshots across `SCRUBJAY_SHOTS` folders and, merged in
  over ssh, `SCRUBJAY_SHOTS_REMOTE`, each with its Nextcloud address from `bin/sj-cloudlink.py`
  (`sj link`, the `/sjview` mapping via `view/sj_view.py`'s `cloud_url`). `hooks/shots-hint.sh`
  (UserPromptSubmit, registered by `bin/claude-sync.sh`) adds them as context when a prompt mentions a
  screenshot. Tests: `tests/test_shots.sh`.
- `hooks/dupe-guard.sh` — SessionStart: when the same conversation is already live in another process
  (from the harness registry via `sjh_live_sessions`), it prints Claude Code hook JSON: `systemMessage`
  for the human (where the copy runs, how to attach), `additionalContext` telling the model to raise
  it first. Silent otherwise; its own hook because a hook's stdout is JSON only when all of it is.
  Registered by `bin/claude-sync.sh`. Tests: `tests/test_dupe_guard.sh`.
- `hooks/push-guard.sh` — PreToolUse (Bash), task sessions only: each `git push` must pass `sj ctl claim`
  for the branch it lands on; deletes, tags, `--all`/`--mirror` and `gh pr merge` are denied as the
  owner's. Registered by `bin/claude-sync.sh`. Tests: `tests/test_push_guard.sh`.
- `bin/keepers/<keeper>.sh` — **the keeper seam**: where a kept agent lives, and how sj finds, attaches
  to, reads and closes it (`sjk_*`; contract in `bin/keepers/README.md`). `SCRUBJAY_KEEPER` picks one
  (default `tmux`; `hc`, herdr-core terminals, is experimental). `bin/sj-keep.sh` starts agents through it
  (`sjk_start`); `bin/sj.sh`, `bin/sj-reap.sh`, `bin/sj-notify.sh` and `hooks/dupe-guard.sh` find them
  through it; the tmux status bar and popup picker stay tmux's own interface. Under hc, `sj-keep.sh
  announce` tells hc how to resume the conversation after a lost core (OSC 7577), and `bin/sj-live.sh`
  labels the terminal (`sj.sid`, `sj.state`). Tests: `tests/test_keeper.sh`, `tests/test_keeper_hc.sh`.
- `sj ctl` / `sj stop` (in `bin/sj.sh`) — agents steering agents on this machine, by session id: `ls`,
  `read`, `wait`, `send` (only through the keeper's idle guard, `sjk_send`: hc yes, tmux refuses),
  `interrupt`, `claim` (may this agent push to a branch: no other live agent, task claim or foreign PR on it), `run` (a task agent: the caller's hc child, stopped by the reaper once done, with an optional git worktree it cleans up; records in `<run>/tasks/`, `sj_task_*` in `bin/lib.sh`), and `stop` = `sj-reap.sh stop` (the reaper's save-publish-stop, never a working or
  attached agent). Nothing answers a permission prompt; the agent-facing rules are in
  `commands/sjctl.md`. Tests: `tests/test_ctl.sh`.
- `bin/sj-reap.sh` — the other half of keeping agents: stray ones (detached and idle 24 h, a duplicate
  copy of one conversation quiet 30 min, or idle 12 h under memory pressure) get their screen saved as
  `<sid>/reaped-*.txt` beside the transcript and are published, then stopped. A detached pane whose
  agent already exited is closed after 1 h, its screen saved to `<run>/reaped/`. Only agents inside sj-*
  tmux sessions; never attached, mid-turn or with a background shell. Cron every 15 min
  (`sj-reap.sh install`, done by onboarding with SCRUBJAY_KEEP on). Tests: `tests/test_reap.sh`.
- `bin/sj.sh` — **the front door for finding and resuming sessions** (`sj`, a function from
  `bin/sj-shell.sh`): `sj ls` lists every agent on every machine (here: `sj-reap.sh rows`, the registry
  joined with tmux; elsewhere: the relayed `<host>/live/*.lease`, shown "as of"; plus what sj-reap
  stopped); `sj` alone opens `bin/sj-pick.py`, a curses picker of the project's sessions (live and
  catalogued, from `sj rows`) whose Enter does what `sj resume` would — in tmux it is a popup on a
  status-bar click or prefix S (tests: `tests/test_pick.sh`); `sj attach` goes to the tmux session
  here or over `ssh -t <alias>`; `sj resume` attaches to a live copy, else `claude --resume` in its
  folder, else the `sj-claude-resume.sh` hand-off, and never starts a second live copy without
  `--force`. It wraps the older commands rather than replacing them.
  Tests: `tests/test_sj.sh`.
- `bin/sj-live.sh` — session leases: which sessions a harness process holds open. Marked from
  lifecycle events (`hooks/live-session.sh`, `hooks/log-session.sh`, the opencode plugin), relayed to
  `<host>/live/*.lease`, judged in `view/sj_view.py`. Never `.json`: the archive walkers would take it
  for a transcript. Tests: `tests/test_live.sh`.
- `bin/sj-status.sh` — the tmux status bar (`tmux/scrubjay.conf` sources it): this pane's agent — its
  project (git repository, worktrees included) ⎇ branch · session id · working/waiting/idle — and the
  project's other sessions here, which a click on the bar offers in a menu to switch to. Built on
  `bin/sj-live.sh`'s sessions and leases plus the process tree (a tmux pane, GreyKnight's `gk`).
  Tests: `tests/test_status.sh`.
- `bin/sj-notify.sh` — notifications: a terminal bell when an agent finishes a turn or stops at a
  permission prompt, with `SCRUBJAY_NOTIFY=on`. Called by `bin/sj-live.sh` on the lease's state change,
  so every harness rings through the same path. Writes BEL to the agent's own terminal, so the sound
  reaches the human through tmux and SSH. Alongside it, a push to the user's own ntfy server
  (`SCRUBJAY_NTFY_URL`/`_TOPIC`/`_TOKEN`, `SCRUBJAY_PUSH=off|detached|always`) when nobody is attached:
  a permission prompt, or a turn ending after `SCRUBJAY_PUSH_MIN_TURN` seconds, with the start of the
  last reply. Sent detached with curl (wget as fallback), deduped per session and kind for 10 min.
  The topic is a capability: it lives only in the user's config, travels in the request body, and is
  never printed (sj-doctor masks it; it posts a test push only with `--push`). `sj-notify.sh test-push`
  sends one. Which place an agent runs in, and whether it is attached, is `sj_keeper_place_of` in
  `bin/lib.sh`, shared with `bin/sj-reap.sh`. Tests: `tests/test_notify.sh`, `tests/test_push.sh`.
- `bin/sj-flow.sh` — workflows: a job with `[[steps]]` (a task, then a review) coordinated through `sj ctl`.
  Task agents end replies with a `STATUS:` line; questions are decided by a short `claude -p` or escalated;
  the review's `VERDICT:` approves or sends changes back. Docs: `docs/jobs.md` (Workflows). Tests: `tests/test_flow.sh`.
- `bin/sj-job.sh` — jobs: agents started on a schedule (`sj job`, `/sjjob`). Specs are
  `<data>/jobs/<name>.toml`, read by `bin/sj-job.py` (TOML → JSON, and the run record from the
  stream-json). A run is `claude -p --permission-mode dontAsk` with the job's settings profile, under a
  per-job lock and timeout; its record (`.run`, never `.json`) is relayed to `<host>/jobs/<job>/`. The
  catalogue row carries `job=/run=/trigger=` (`sj_log_row`). Timers are systemd user units from
  `sj job install`. Shown under Jobs in `/sjview` (`/api/jobs`). Each workflow gets a `/flow-<name>`
  skill (`sj job skills`, from `claude-sync.sh`; `{{args}}` in its prompts). Docs: `docs/jobs.md`. Tests:
  `tests/test_jobs.sh`.
- `bin/sj-moves.sh` — the moves ledger (`<data>/moves/<host>.tsv`): where a path went after a session
  recorded it. Applied at read time by the viewer, told to a resumed agent by `hooks/sync-session.sh`,
  and fed to `bin/sj-resume.sh`'s rewrite map. Transcripts are a record and are not edited. Tests:
  `tests/test_moves.sh`.
- `bin/sj-projects.sh` — project links (`<data>/projects/<host>.tsv`): which projects are one, and from
  when. Applied at read time by the viewer as each session's `lane` and `line`; the catalogue keeps
  what it recorded. Tests: `tests/test_projects.sh`.
- `mcp/sjmcp_server.py` — the read-only archive MCP server (`uv run --script`). Besides the archive
  tools, `sj_live` (leases: here read live, other hosts as relayed) and `sj_jobs` (run records) let a
  supervising agent check on others without a shell; `view/sj_view.py` shares their readers
  (`read_leases`, `job_specs`, `job_records`). Tests: `tests/test_sjmcp.sh`, `tests/test_sjmcp_live.sh`.
  `bin/sjmcp-serve.sh` is its receiver-side forced command, and also answers `resolve`/`fetch` over
  `$SSH_ORIGINAL_COMMAND` so write-only `rsync-wg` hosts have a read path for hand-off.
- `view/` — the session map behind `/sjview`: `sj_view.py`, a stdlib-only local server built on
  sjmcp's readers; `artefacts.py`, which reads what a session changed (files, repos, PRs, commits)
  from its readable transcript; and `index.html`, its one self-contained page. Started and stopped by
  `bin/sj-view.sh`; never left running. Its only writes are a line in the moves ledger or the project links,
  and job specs and profiles through `sj job edit` (the workflow editor). Tests: `tests/test_view.sh`.
- `bin/sj-flowedit.py` — the workflow editor's engine, behind `sj job edit`: a spec read as written and
  written back (header kept, checked by `sj-job.py spec` first), profiles with who uses them and their
  escape hatches, "would this command run?" against the merged rules, and the rules past runs were
  refused. Every GUI calls it; none holds logic of its own. Tests: `tests/test_flowedit.sh`.
- `sounds/` — `wood.wav`, the notification bell users point their terminal at (docs: day-to-day →
  Notifications), and `make-wood.py`, its source. Nothing runs the script.
- `commands/` — the generic `/dc*` slash commands shipped with the app.
- `mods/scrubjay-ui/` — the optional Claude Code mod (TypeScript hooks module) that draws scrubjay
  in the native interface; listed by `.claude-plugin/marketplace.json`. Tests:
  `claude plugin test mods/scrubjay-ui` (local only — CI has no `claude`).
- `skeleton/host/` — template copied when registering a new machine.
- `docs/` — the documentation site (also the source for the published site + `llms.txt`).

## Assisted install — onboarding a new machine

A common reason a user opens you here is *"set up scrubjay on this machine."* Drive
`bin/onboard.sh` for them — it is interactive, but every prompt honors a preset env var, so
you can gather the choices in chat and run it unattended. (This mirrors the `/sjonboard`
command in `commands/sjonboard.md`, which only exists *after* install — on a fresh clone you
are the front-end.)

The user does **not** fork this repo — it's the app and runs from upstream. Their content lives in
private repos under their own account (`scrubjay-data`; `scrubjay-chats` on the `git` backend;
`scrubjay-memory` for memory). `bin/sj-bootstrap.sh` creates + seeds any that are missing, using the
`gh` CLI. It refuses to treat the upstream account as the user's, so `SCRUBJAY_OWNER` matters.

Steps:

1. **Gather choices in chat:** the GitHub account that will own their private repos
   (`SCRUBJAY_OWNER` — default `gh api user`); stable host name; relay backend (`rsync-wg` /
   `local` / `git` / `off` — present them as peer options, no default) and its settings — for
   `rsync-wg`/`git` the receiver `user` / `host` / `port` / rrsync-`path`; for `local` either the
   already-mounted NAS storage path (`LOCAL_CHATS`) **or** the share details so onboard mounts it
   for you (`SCRUBJAY_NAS_SERVER` / `_EXPORT` / `_PROTO=nfs|cifs` / `_MOUNTPOINT`, plus
   `SCRUBJAY_STORAGE_DIR` for the archive directory's name on the share — default
   `scrubjay-storage`, may nest but must stay inside the mountpoint; via
   `bin/sj-mount.sh` — see below); which coding harnesses to sync config into (`SCRUBJAY_HARNESSES` — onboard
   auto-detects installed ones via each adapter's PATH-based `sjh_present`, so you usually only
   set this to override, e.g. an opencode that isn't on PATH yet); whether to ring the terminal bell
   when an agent finishes a turn (`SCRUBJAY_NOTIFY=on|off`); whether to push to their phone when an agent
   waits and nobody is attached — ask only for their ntfy server's URL (`SCRUBJAY_NTFY_URL`). Onboard
   then writes a random topic it never prints. Never ask for the topic, never set
   `SCRUBJAY_NTFY_TOPIC` yourself, and never read it from the config: it is a secret. Tell the user to
   read it in a terminal of their own (`grep SCRUBJAY_NTFY_TOPIC ~/.config/scrubjay/config`) and
   subscribe to it in the ntfy app, and relay the phone steps onboard prints (on an iPhone the server
   needs `upstream-base-url`). On a machine that is already onboarded, `bin/sj-notify.sh setup <url>`
   does the same on its own. With the push on, ask for the link a tap opens on this host in their
   phone's SSH app (`SCRUBJAY_PUSH_SSH_URL`, e.g. `ssh://user@host:22`), and whether to keep the
   bell and push quiet at night (`SCRUBJAY_QUIET_HOURS`, e.g. `22:00-07:00`). Where Claude sessions
   are kept in tmux, ask whether they get Remote Control
   (`SCRUBJAY_CLAUDE_RC=on|off`): say plainly that whoever is in their claude.ai account can then steer
   those agents, and that Trusted Devices in claude.ai limits that to enrolled devices; and whether to enable
   cross-machine memory (on the `git` backend this puts real filesystem paths in a private GitHub
   repo — surface that trade-off, don't just enable it).
2. **Confirm, then run non-interactively** from the clone, e.g.:

   ```sh
   SCRUBJAY_OWNER=<gh-user> SCRUBJAY_HOST=<host> SCRUBJAY_BACKEND=<backend> \
   SCRUBJAY_HARNESSES="claude opencode" \
   RECV_USER=<user> RECV_HOST=<host-or-ip> RECV_PORT=<port> RECV_PATH=<rrsync-root> \
   bash ./bin/onboard.sh </dev/null
   ```

   (Omit the `RECV_*` for `local`/`off`. For `local`: `LOCAL_CHATS=<path>` if the NAS is already
   mounted, else preset `SCRUBJAY_NAS_SERVER=<nas> SCRUBJAY_NAS_EXPORT=<share> SCRUBJAY_ASSUME_YES=1`
   so onboard runs `sj-mount.sh` and installs the mount (systemd `.mount` unit, sudo) unattended —
   for `cifs` it prints how to place a mode-600 credentials file, which stays yours to create. Omit
   `SCRUBJAY_HARNESSES` to accept auto-detection.)
3. **Report what changed** and surface the manual step below.

If `gh` is absent, `sj-bootstrap.sh` prints the exact `gh repo create` commands and stops. Relay
those to the user and let *them* run them — creating repos on someone's account is theirs to do.

### The other side: the archive host

If the user picks a peer-to-peer backend and has no receiver yet, **say that scrubjay sets that box
up too** — `bin/onboard-receiver.sh`, run *on the receiver* from a clone there. Testers have
concluded the NAS side simply wasn't covered, because every prompt here asks for receiver details as
if the box were already done. It provisions the archive root, reports per-role dependencies
(`rrsync` / `git-shell` / `uv`), and authorizes one client key per role. It runs unprivileged and
**prints** — never applies — anything needing root or the router (sshd, firewall, WireGuard, DDNS,
`bin/sj-mount.sh` for a disk, `bin/sj-snapshot.sh` for snapshots). You cannot run it from here; it
is the user's to run there, like the step below.

### ⚠️ The one step you must NOT do for the user

For the peer-to-peer backends, `onboard.sh` (and `onboard-memory.sh`) **print an
`authorized_keys` line**. That line must be pasted into the **receiver** account's
`~/.ssh/authorized_keys` **by a human with root on the receiver** — this is a deliberate
anti-self-authorization design: a new machine must not be able to grant itself access. **Do
not** attempt to install it, ssh in to add it, or work around it. Print the exact line and
tell the user to add it on the receiver. Until they do, that host's sync silently no-ops.

Tell them the easy way to apply it: copy this host's `.pub` to the receiver and run
`bin/onboard-receiver.sh --authorize <relay|memory|mcp> <client.pub>` **there** — it derives the
forced command and appends safely (an `authorized_keys` file with no trailing newline otherwise
splices the new key onto the previous one and breaks both). That is still a human on the receiver;
it does not make the step yours.

## Git & PR workflow

- **Branch, then PR.** Work on this repo goes through a pull request with a real description —
  never straight to `main`. **Do not merge until the maintainer explicitly asks.** (The private
  content repos — `scrubjay-data`, `scrubjay-chats`, `scrubjay-memory` — are the opposite: push
  direct, no PR.)
- **This repo squash-merges, and squash-merge is the only method enabled** (`allow_rebase_merge`
  and `allow_merge_commit` are both false). That is a deliberate choice — one clean commit per PR,
  carrying the PR's full reasoning — and it has one consequence you must design around:
- **Never stack a PR on another PR's branch.** Squashing replaces the parent's commits with a new
  commit of a different identity, so the moment the parent merges, the child's branch is proposing
  changes that are already on `main`: it goes `CONFLICTING`. Worse, deleting the parent branch
  **closes** the child, and a closed PR whose base branch is gone can be neither reopened nor
  retargeted — the review thread is unrecoverable and the work has to be re-opened under a new
  number. If a follow-up depends on unmerged work, **merge the parent first, then branch from the
  updated `main`.** Sequential work does not need a stack; it needs an order.
  (If genuinely parallel stacked work ever becomes necessary, enable rebase-merge for it first —
  rebase preserves commit identity, which is the property stacking depends on.)
- **Flag branches that nothing hinges on.** Merged and abandoned branches accumulate silently.
  When you finish a piece of work here, check `gh pr list --state open` against
  `gh api repos/<owner>/scrubjay/branches -q '.[].name'` and tell the maintainer which remote
  branches have no open PR and are either already merged or long stale — one line, as a
  suggestion. **Deleting a branch is the maintainer's call, not yours**; name them and let them
  decide. Note `git branch -a` will also show stale *local* remote-tracking refs for branches
  already deleted on GitHub — run `git fetch --prune` before believing that list.

## Safety & conventions

- **Never** read or commit credentials, `.env` files, or `*.key`. The `.gitignore` blocks
  `*.jsonl`, `*.credentials*`, and `.claude.json`; keep it that way.
- This repo is public-safe: don't introduce real hostnames, personal paths, IPs, or emails.
  Use RFC-safe placeholders (`192.168.x`, `home.ddns.example`, `scrubjay-rx`, `laptop`).
- **Do** add the `Co-Authored-By: Claude` trailer to commits and PRs made here. This repo is an
  exception to the maintainer's usual "only my name in history" rule, and deliberately so: scrubjay
  is a tool for agentic coding, much of it is written with one, and the history should say so
  rather than quietly imply otherwise. Configured in `.claude/settings.json` (project scope, so it
  applies to this repo only) — do not "helpfully" strip it.
- **Every new source file gets the licence header — no exceptions.** scrubjay is FSL-1.1-ALv2 from
  the tag `v0.2.0-mit` onward (MIT before it; see [`docs/licensing.md`](docs/licensing.md)), so a
  file no longer answers *"under what terms does this ship?"* on its own. Every new `.sh`, `.py` or
  `.js` starts with these two lines, directly under the shebang:

  ```sh
  # SPDX-License-Identifier: FSL-1.1-ALv2
  # Copyright (c) 2026 Hendrik Baacke. See LICENSE.
  ```

  `//` instead of `#` for JavaScript. In `mcp/sjmcp_server.py` the header sits *below* the PEP 723
  `# /// script` block so the metadata stays adjacent to the shebang — same rule for any future
  script with inline metadata. Do **not** add it to Markdown, JSON, or anything under `skeleton/`:
  JSON cannot carry a comment, prose is covered by `LICENSE`, and `skeleton/` is seed content that
  becomes the *user's* private data repo. `tests/test_license_headers.sh` enforces this and reads
  untracked files too, so a file you just wrote fails the suite before it is ever committed — run
  `bash tests/run.sh license_headers` after adding files.
- **`NOTICE` is attribution, not terms.** Extend it when third-party code is vendored; never put
  grants, restrictions or prose in it. `LICENSE` governs.
- **Don't describe this repo as "open source."** It is public and source-available; the FSL forbids
  reselling it as a competing product. "Open source" in docs or a PR description is now inaccurate.
- Shell scripts are `bash`, `set -uo pipefail`; match the surrounding style.
- **Stay portable across GNU and BSD userlands.** Supported platforms are Linux and WSL 2, with
  macOS best-effort (see the Platforms table in `docs/onboarding.md`). GNU-only spellings —
  `stat -c`, `find -printf`, `date -d`, bare `sed -i`, `readlink -f`, `realpath -e`, `timeout`,
  `xargs -r` — fail *quietly* on macOS, usually into a plausible wrong answer. Use the shims at the
  top of `bin/lib.sh` (`sj_size`, `sj_mtime`, `sj_epoch_ymd`, `sj_sed_i`, `sj_realpath`,
  `sj_timeout`, `sj_ls_by_mtime`); for a script's own app-root bootstrap use
  `cd -P "$(dirname "${BASH_SOURCE[0]}")/.."`, never `readlink -f`. `tests/test_portability.sh`
  pins these contracts.
- If you change docs, verify with `pip install -r requirements-docs.txt && mkdocs build --strict`.
- **Run `tests/run.sh` before you open a PR.** CI runs it on every PR (`.github/workflows/test.yml`),
  alongside shellcheck+CodeQL code scanning (`code-scanning.yml`) and the lint gate (`lint.yml`).
  Coverage (kcov → Codecov) is deliberately *informational*: report what it says, don't add tests
  that only exist to move it. Neither of the code-scanning workflows may grow a `paths:` filter —
  a skipped run produces no analysis, and the ruleset that requires code scanning results treats
  that as "missing", which strands docs-only PRs.
