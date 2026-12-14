# Reference — useful commands

Day-to-day this all runs from hooks; reach for these when you want to do something by hand. Paths assume the default `~/.scrubjay/` layout from [Onboarding](https://henba1.github.io/scrubjay/onboarding/index.md) (if you cloned elsewhere, adjust, or run `bin/*` from inside the repo). For the in-session `/sj*` commands, see [Slash commands](https://henba1.github.io/scrubjay/slash-commands/index.md).

## Apply / refresh config now

Normally automatic at session start/end:

```
~/.scrubjay/scrubjay/bin/claude-sync.sh           # re-apply data-repo config into ~/.claude
~/.scrubjay/scrubjay/bin/claude-sync.sh --force   # also back up + replace real (non-symlink) files
~/.scrubjay/scrubjay/bin/claude-index-chats.sh    # rebuild this host's chats.index.json
```

## Pull the latest from your other machines

The SessionStart hook does both for you:

```
git -C ~/.scrubjay/scrubjay-data pull             # config, rules, memory, templates, logs
git -C ~/.scrubjay/scrubjay      pull             # the scripts & hooks themselves
```

## Check this machine is actually syncing

Every subsystem is best-effort and hook-invoked with its output discarded, so a machine can be degraded — relaying nothing, publishing memory nowhere — while each session still looks fine. This checks the wiring rather than the last attempt, and exits non-zero if anything is wrong.

```
~/.scrubjay/scrubjay/bin/sj-doctor.sh            # everything (or /sjdoctor in a session)
~/.scrubjay/scrubjay/bin/sj-doctor.sh memory     # just one subsystem — skips the other probes
~/.scrubjay/scrubjay/bin/sj-doctor.sh --list     # what can be checked
```

Read-only: it never writes, pushes or installs. Each failure comes with a `fix:` hint. On the peer-to-peer backends the usual finding is that this host's key isn't in the receiver's `authorized_keys` yet — which a human with root on the receiver has to fix, by design.

## Recover a session that ended badly

Everything that records a session — its catalogue row, the transcript relay, the readable rendering — hangs off the session-end hook. A `kill -9`, a closed terminal, a dropped SSH connection or a power cut skips it, and nothing else notices: the relay breadcrumb is written by the ship that never ran, so there is no failure to report. The transcript itself is safe on disk the whole time; what is missing is every trace that the session happened.

The start of your next session sweeps these up automatically, and says so when it does. To look, or to sweep now:

```
~/.scrubjay/scrubjay/bin/sj-doctor.sh sessions       # anything stranded? (read-only)
~/.scrubjay/scrubjay/bin/sj-reconcile.sh --dry-run   # …and exactly which sessions
~/.scrubjay/scrubjay/bin/sj-reconcile.sh             # catalogue + archive them now
~/.scrubjay/scrubjay/bin/sj-reconcile.sh --all       # including the pre-scrubjay back catalogue
```

The automatic pass only considers sessions untouched for 30 minutes (a live session in another terminal is still writing) and modified in the last 14 days, and it does at most 25 per run so a backlog cannot slow a session's startup. `--all` lifts every one of those limits.

A recovered session is dated when it *died*, not when it was recovered, so it sorts into the catalogue where it belongs. Its topic is the session's first prompt: the sweep runs inside session start, so it makes no model call. Resume the session and end it normally to get a model-written one.

## Find a past chat across every machine

```
git -C ~/.scrubjay/scrubjay-data pull
grep -i <keyword> ~/.scrubjay/scrubjay-data/logs/*.log
```

That searches the catalogue's topics. To search what was actually *said* — every session's readable transcript, on a machine that can read the archive as files (`local` or `git` backend) — use `bin/sj-grep.sh` (`/sjgrep` drives it from a session):

```
~/.scrubjay/scrubjay/bin/sj-grep.sh borg prune                    # sessions mentioning either, best first
~/.scrubjay/scrubjay/bin/sj-grep.sh --all borg "retention policy" # only those mentioning both
~/.scrubjay/scrubjay/bin/sj-grep.sh borg host=nas since=2026-09-01 head=50 --limit=5
~/.scrubjay/scrubjay/bin/sj-grep.sh 1a2b3c4d -- prune             # inside one session
~/.scrubjay/scrubjay/bin/sj-grep.sh --json borg                   # one JSON object per line, for tools
```

Scope takes the `sj-table.sh` filters (`host= project= harness= model= topic= since= until=`, `head=N tail=N [a:b]`) plus `session=<sid8>[,…]`. Matching is literal and case-insensitive. Each hit prints with its turn and line number — the same numbers `sj_get(turns=…, lines=…)` slices by. Exit `0` hits, `1` none, `2` usage, `3` no filesystem view of the archive (`rsync-wg`, or the NAS is not mounted). With `--json` each session is one line, `{"type":"session", "rank", "sid", "sid8", "harness", "host", "project", "date", "ts", "topic", "path", "hits", "terms_hit", "term_hits": {term: n}, "turns", "snippets": [{"turn", "line", "start", "end", "text"}]}`, and a final `{"type":"summary", "terms", "mode", "in_scope", "matched", "shown", "capped", "archive"}` closes the stream.

## Look at an artefact in the terminal

```
art shot.png               # an image, drawn in the terminal
art -p 2 report.pdf        # one PDF page (default: the first three)
art notes.md data.csv      # Markdown with its images inline; CSV as a table
```

`bin/sj-art.py`, linked as `~/.local/bin/art` by `claude-sync.sh` where `~/.local/bin` exists. In a terminal that draws Kitty graphics (Herdr, Ghostty, Kitty, WezTerm) images show at full resolution; elsewhere as text symbols (`-f symbols|sixels|kitty` forces one). Run it in a pane on the machine that has the file: the picture travels in the terminal stream, over whatever SSH link that pane already uses. Needs `chafa`; `poppler-utils` for PDF; ImageMagick for SVG; `python3-rich` for formatted Markdown and tables (plain text without it). A missing tool is named, and the other files still show.

## Show the agent your latest screenshot

Say "screenshot" in a prompt (also *screen shot*, *screengrab*, *snip*, *Bildschirmfoto*) and `hooks/shots-hint.sh` hands the model the newest three before it starts: age and path, and for the newest its Nextcloud address when the folder is shared there. The agent opens the right file without searching. Any other prompt costs one pattern match.

```
sj shots            # the newest 3: age, path, Nextcloud link
sj shots 1 --paths  # only the newest path
sj link <path>…     # a file's or folder's Nextcloud address (the /sjview settings)
```

Each machine names its folders in `~/.config/scrubjay/config`: `SCRUBJAY_SHOTS` (several split by `:`), and `SCRUBJAY_SHOTS_REMOTE=<host>:<dir>` for a folder on a machine it reaches over ssh: both are merged, newest first. Send every device's screenshots to one shared folder (a NAS share your phone and laptop upload to) and each machine points at it, directly or over ssh.

## Keep a written artefact (a note)

`/sjnote` from inside a session is the usual way; the script is also usable directly, and reads the body from stdin.

```
~/.scrubjay/scrubjay/bin/sj-note.sh --topic "fsl impact on document b" < analysis.md
~/.scrubjay/scrubjay/bin/sj-note.sh --from /tmp/…/scratchpad/briefing.md   # promote an existing file
ls ~/.scrubjay/scrubjay-memory/*/notes/                                    # what's kept, this machine
```

Notes land in `<memory>/<project>/notes/` and publish immediately. They are **not** loaded into future sessions — read them back with `/sjrecall`, `/sjbrowse note`, or `sj_list(type="note")`.

## Find and resume a session: `sj`

The one command for getting back into a session, wherever it runs or ran. Installed with the [shell integration](https://henba1.github.io/scrubjay/handoff/#from-a-terminal-claude-resume-sid); by path it is `~/.scrubjay/scrubjay/bin/sj.sh`.

```
sj [--all] [--live]            # the picker: this project's sessions, live and past; Enter goes back in
sj ls                          # every agent on every machine: state, idle, tmux session, folder, topic
sj attach <tmux-name|sid8>     # tmux attach here, or ssh -t <host> tmux attach on the machine running it
sj resume <sid8>               # attach if it still runs, else claude --resume in its folder, else hand it off
sj resume --force <sid8>       # start a second copy although one is live (they diverge)
sj where <sid8>                # the tmux session holding it on this machine
sj view [<sid8>|<project>]     # the session map in a browser, on that session or project (else this folder's)
```

It wraps `tmux attach`, `claude -c` / `--resume`, `claude resume <sid>`, `/sjresume` and `sj-reap.sh ls`. Other hosts are reached by SSH alias: the host name when it is a `Host` in `~/.ssh/config`, or `SCRUBJAY_SSH_HOSTS="host=alias …"`. Details: [Keeping agents alive](https://henba1.github.io/scrubjay/keep-alive/#finding-and-resuming-sessions-sj).

## Continue another machine's chat here

Stage it, then resume with Claude Code's own picker — see [handoff.md](https://henba1.github.io/scrubjay/handoff/index.md).

```
~/.scrubjay/scrubjay/bin/sj-resume.sh --list       # what's resumable, from other machines
cd <the project dir on this machine>
~/.scrubjay/scrubjay/bin/sj-resume.sh <sid8>       # stage it (rewrites the other host's paths)
claude --resume <sid>                              # …or /resume inside a session here
```

Or in one step from a terminal, with the [shell integration](https://henba1.github.io/scrubjay/handoff/#from-a-terminal-claude-resume-sid) installed (`~/.scrubjay/scrubjay/bin/sj-shell-install.sh`, once per machine):

```
claude resume <sid8>                               # also: claude --resume <sid8>, claude -r <sid8>
```

## Keep agents running when the terminal closes

```
echo ': "${SCRUBJAY_KEEP:=ssh}"' >> ~/.config/scrubjay/config   # needs tmux on this machine
claude                                      # runs inside tmux session sj-claude-<folder>
sj ls                                       # what's running, here and on your other machines
sj attach sj-claude-<folder>                # back in (or its sid8); Ctrl-b d to detach again
```

Setup, what is and isn't wrapped, and a short tmux primer: [Keeping agents alive](https://henba1.github.io/scrubjay/keep-alive/index.md).

## Register the current machine (first-time onboarding)

```
~/.scrubjay/scrubjay/bin/claude-register-host.sh --host <name>
```

## Toggle behaviour

Set in `~/.config/scrubjay/config` (persistent) or inline before a command (one-off) — no file editing needed:

| Env var                                                      | Effect                                                                                                                                                                                                                                                                                                                                                                                                    |
| ------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `SCRUBJAY_TRANSCRIPT_BACKEND=off`                            | pause session shipping (other values: `local`, `rsync-wg`, `git`)                                                                                                                                                                                                                                                                                                                                         |
| `SCRUBJAY_NOSYNC=1`                                          | skip the start-of-session pull + sync entirely                                                                                                                                                                                                                                                                                                                                                            |
| `SCRUBJAY_SYNC_NOPULL=1`                                     | sync at start but don't `git pull` first                                                                                                                                                                                                                                                                                                                                                                  |
| `SCRUBJAY_NOSHIP=1`                                          | end the session without shipping its transcript                                                                                                                                                                                                                                                                                                                                                           |
| `SCRUBJAY_NOTIFY=on`                                         | ring the terminal bell when an agent finishes a turn or asks for a permission ([Notifications](https://henba1.github.io/scrubjay/day-to-day/#notifications))                                                                                                                                                                                                                                              |
| `SCRUBJAY_NTFY_URL=<url>`, `SCRUBJAY_NTFY_TOPIC=<topic>`     | your ntfy server and topic: push to your phone when an agent waits and nobody is attached. The topic is a secret, so keep it in the config file. `bin/sj-notify.sh setup <url>` writes both, with a random topic ([Push to your phone](https://henba1.github.io/scrubjay/day-to-day/#push-to-your-phone))                                                                                                 |
| `SCRUBJAY_NTFY_TOKEN=<token>`                                | an ntfy access token, sent as a bearer token (optional)                                                                                                                                                                                                                                                                                                                                                   |
| `SCRUBJAY_PUSH=detached`                                     | when to push: `detached` (the default once URL and topic are set) only for agents in a tmux session nobody is attached to, `always` wherever they run, `off` never                                                                                                                                                                                                                                        |
| `SCRUBJAY_PUSH_MIN_TURN=<secs>`                              | a turn ending is pushed only after this much work (default 300). A permission prompt is always pushed                                                                                                                                                                                                                                                                                                     |
| `SCRUBJAY_PUSH_SSH_URL=<url>`                                | what a tap on a push opens: this host in your phone's SSH app, e.g. `ssh://you@10.0.0.5:22` ([Tap to get back in](https://henba1.github.io/scrubjay/day-to-day/#tap-to-get-back-in))                                                                                                                                                                                                                      |
| `SCRUBJAY_LOGIN_OFFER=off`                                   | at an SSH login, don't ask to attach to an agent a push was just sent for (default on; `SCRUBJAY_LOGIN_OFFER_WINDOW`, seconds, default 1800, says how recent) ([Tap to get back in](https://henba1.github.io/scrubjay/day-to-day/#tap-to-get-back-in))                                                                                                                                                    |
| `SCRUBJAY_QUIET_HOURS=22:00-07:00`                           | no bell and no push in this window, local time; it may wrap midnight ([Quiet hours](https://henba1.github.io/scrubjay/day-to-day/#quiet-hours))                                                                                                                                                                                                                                                           |
| `SCRUBJAY_CLAUDE_RC=on`                                      | a Claude session kept in tmux gets Remote Control: the Claude app can open and steer it, and a push links to it ([Remote Control for Claude](https://henba1.github.io/scrubjay/keep-alive/#remote-control-for-claude))                                                                                                                                                                                    |
| `SCRUBJAY_TURN_PUBLISH=0`                                    | publish only at session end, not after every turn (takes effect at the next `claude-sync.sh`)                                                                                                                                                                                                                                                                                                             |
| `SCRUBJAY_CHECKPOINT_TURNS=10`, `SCRUBJAY_CHECKPOINT_MIN=30` | a checkpoint: the turn that reaches either publishes like the session end. `0` turns one off; both `0`, never                                                                                                                                                                                                                                                                                             |
| `SCRUBJAY_LOG_NOGIT=1`                                       | append the log line but don't commit/push it                                                                                                                                                                                                                                                                                                                                                              |
| `SCRUBJAY_NORECONCILE=1`                                     | don't sweep for sessions that ended without a clean exit                                                                                                                                                                                                                                                                                                                                                  |
| `SCRUBJAY_FLOW_MAX_QUESTIONS=3`                              | questions a workflow's coordinator answers for its task agent before it asks you                                                                                                                                                                                                                                                                                                                          |
| `SCRUBJAY_FLOW_CI_WAIT=600`                                  | seconds a workflow waits for an approved pull request's CI checks before asking you to merge; checks still running then are named in the question                                                                                                                                                                                                                                                         |
| `SCRUBJAY_JOB_KEEP_DAYS=30`                                  | days a job's runs (records, streams, output, log lines) are kept, here and in a `local` archive; `0` keeps all                                                                                                                                                                                                                                                                                            |
| `SCRUBJAY_TASK_AFTER=1800`                                   | seconds a task agent (`sj ctl run`) may sit idle after its turn before the reaper stops it and removes its clean worktree                                                                                                                                                                                                                                                                                 |
| `SCRUBJAY_REAP=on`                                           | stop stray kept agents after saving their screen and publishing them: detached and idle 24 h (warned at 12 h), a duplicate copy of one conversation quiet 30 min, idle 12 h under memory pressure. `warn` only logs, `off` never runs. Thresholds `SCRUBJAY_REAP_WARN`/`_AFTER`/`_DUP_AFTER` (seconds). See [Keeping agents alive](https://henba1.github.io/scrubjay/keep-alive/#stray-agents-are-reaped) |
| `SCRUBJAY_KEEP=ssh`                                          | run interactive agents inside tmux when launched over SSH, so closing the terminal doesn't kill them (`always`: whenever outside tmux; default `off`). See [Keeping agents alive](https://henba1.github.io/scrubjay/keep-alive/index.md)                                                                                                                                                                  |
| `SCRUBJAY_KEEPER=tmux`                                       | what keeps those agents (`bin/keepers/<name>.sh`): `tmux`, or `hc` (experimental, see [herdr-core](https://henba1.github.io/scrubjay/keep-alive/#experimental-herdr-core-hc-instead-of-tmux))                                                                                                                                                                                                             |
| `SCRUBJAY_HC_APP=on`                                         | under `hc`: label each kept agent so the Herdr app shows it (a space per folder); `off` keeps them out of the app                                                                                                                                                                                                                                                                                         |
| `SCRUBJAY_SSH_HOSTS="<host>=<alias> …"`                      | the SSH alias `sj attach` / `sj resume` use to reach a host whose scrubjay name is not itself an alias in `~/.ssh/config`                                                                                                                                                                                                                                                                                 |
| `SCRUBJAY_SJ_RECENT=<s>`                                     | how far back `sj ls` lists ended and exited sessions (default 86400, a day)                                                                                                                                                                                                                                                                                                                               |
| `SCRUBJAY_VIEW_PORT=<n>`                                     | the port `/sjview` listens on (default 7787; the next free one if taken)                                                                                                                                                                                                                                                                                                                                  |
| `SCRUBJAY_SHOTS=<dir>:<dir>`                                 | where screenshots land on this machine, for `sj shots` and the screenshot hook (default `~/Pictures/Screenshots:~/Screenshots:~/Desktop`)                                                                                                                                                                                                                                                                 |
| `SCRUBJAY_SHOTS_REMOTE=<host>:<dir>`                         | a screenshot folder on another machine, read over ssh and merged with the local ones; the newest are copied to `$SCRUBJAY_ASSETS/shots/`                                                                                                                                                                                                                                                                  |
| `SCRUBJAY_SHOTS_HOOK=0`                                      | turn off the hook that hands a prompt mentioning a screenshot the newest screenshots' paths                                                                                                                                                                                                                                                                                                               |
| `SCRUBJAY_VIEW_NEXTCLOUD=<url>`                              | your Nextcloud's address: `/sjview` links folders and files it also shows into its Files app (needs the map below)                                                                                                                                                                                                                                                                                        |
| `SCRUBJAY_VIEW_NEXTCLOUD_MAP=<local>=<remote>`               | which local folder Nextcloud shows as which folder, e.g. `/mnt/nas=/NAS`; several split by `;`                                                                                                                                                                                                                                                                                                            |
| `SCRUBJAY_VIEW_IDLE=<min>`                                   | minutes without a request before the `/sjview` viewer stops (default 30; `0` = never)                                                                                                                                                                                                                                                                                                                     |
| `SCRUBJAY_AI_TOPIC=0`                                        | don't ask Haiku for the session's topic (one `claude -p` call per session end with new prompts, on your own usage); use its first prompt                                                                                                                                                                                                                                                                  |

## Re-home the scrubjay clones

Move the machinery (e.g. out of `~/code` into `~/.scrubjay`):

```
mkdir -p ~/.scrubjay
mv ~/code/scrubjay ~/code/scrubjay-data ~/code/scrubjay-chats ~/.scrubjay/

# repoint the machine-local pointer at the new location
cat > ~/.config/scrubjay/config <<'EOF'
: "${SCRUBJAY_DATA:=$HOME/.scrubjay/scrubjay-data}"
: "${SCRUBJAY_CHATS:=$HOME/.scrubjay/scrubjay-chats}"
: "${SCRUBJAY_TRANSCRIPT_BACKEND:=git}"
EOF

~/.scrubjay/scrubjay/bin/claude-sync.sh   # rebuild the ~/.claude symlinks at the new path
```

`claude-sync.sh` recomputes the app location from its own path and re-links every scope, so nothing else needs touching. Confirm with `readlink -e ~/.claude/{CLAUDE.md,commands,agents,hooks}` (no dangling links). The pinned host name in `~/.config/scrubjay/host` is unaffected. This is machine-local — nothing to commit.
