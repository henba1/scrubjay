# Keeping agents alive

Close the terminal an agent runs in (or lose the SSH connection to it) and the agent dies with
it, mid-turn. The terminal hangs up, the shell passes the hang-up on, and Claude Code, opencode or
codex exits wherever it was. scrubjay can run interactive agents inside
[tmux](https://github.com/tmux/tmux/wiki) instead. Then a dropped connection only *detaches* you,
the agent keeps working, and you attach again later from any terminal.

## Setup

You need two things: **tmux** on the machine the agent runs on, and the setting that turns this on.

```sh
sudo apt install tmux        # Debian/Ubuntu/Raspberry Pi OS; brew install tmux, dnf, pacman …
echo ': "${SCRUBJAY_KEEP:=ssh}"' >> ~/.config/scrubjay/config
```

You also need the [shell integration](handoff.md#from-a-terminal-claude-resume-sid). Its `claude`,
`opencode` and `codex` functions route a launch through `bin/sj-keep.sh`. `bin/onboard.sh` asks
about both, and `/sjdoctor` reports what's missing, with the install command for your system.

| `SCRUBJAY_KEEP` | Effect |
|---|---|
| `off` (default) | agents run as before |
| `ssh` | wrap when the shell came in over SSH. That's where sessions get lost, and the recommended setting |
| `always` | wrap whenever you're not already inside tmux |

### Why tmux isn't bundled

tmux is a distro package with its own security updates, built per architecture and per OS.
Shipping a copy would mean scrubjay owning those updates for Linux on arm64 and x86-64, WSL and
macOS. Every package manager already carries it, and most servers and HPC login nodes have it
installed. So scrubjay treats it like `rsync` or `uv`: an optional dependency it detects, reports
and tells you how to install, never something it installs as root for you.

## Finding and resuming sessions: `sj`

**`sj` is the way to find a session and get back into it**, wherever it runs. It is a shell function
from the [shell integration](handoff.md#from-a-terminal-claude-resume-sid) (`bin/sj.sh`; without the
integration, run `~/.scrubjay/scrubjay/bin/sj.sh` by path).

```sh
sj                     # the picker: this project's sessions, live and past, on every machine
sj ls                  # every agent on every machine: host, sid, state, idle, tmux session, folder, topic
sj attach <name|sid8>  # back into a running one: tmux here, or ssh -t <host> tmux attach there
sj resume <sid8>       # continue one, by whichever path fits, and it says which
sj view [<sid8>]       # the session map in a browser, opened on that session (else this project)
```

### The picker

`sj` on its own (or `sj pick`) opens a full-screen list of the sessions of the project you are in:
the git repository, worktrees included, and the same repository on your other machines. Live ones come
first, then the rest newest first. Sessions that never got a title are left out (`e` shows them).
For several sessions in one folder, the panel beside the list shows what tells them apart: the title,
the first and the last prompt, and how the last reply ended. It also says what Enter will do.

```text
 widget  ·  5 sessions, 2 live                       Enter go · Tab all · / filter · v view · ? keys
 ● a1b2c3d4  working   2m  sj-claude-widget*      Retry backoff for the uploader
 ○ 9f8e7d6c  idle      1h  @laptop                Flaky upload test on CI
 · 77aa0c1e            3h                         Upload size limit, config and docs
 · 4c5d6e7f            2d                         Release 1.4 notes
```

| key | does |
|---|---|
| Enter | go back into it, the way `sj resume` would: switch to its tmux session, or resume it in its folder, or hand it off from the archive. It never starts a second copy of a live session |
| Tab | this project ⇄ every project (`sj --all` opens on every project) |
| `/` | filter by words in the title, id, host or branch |
| `l` | live sessions only (`sj --live`) |
| `v` | start the [session map](session-viewer.md) on this session, and copy its address |
| `y` | copy the session id |

In tmux, **a click on the left of the [status bar](#the-status-bar)** or **prefix `S`** opens the
same picker in a popup, on the clicked pane's project (tmux 3.2 and later). There, Enter on a session
that isn't running starts it in a new kept `sj-*` session and switches to it, so the pane you came
from stays as it was.

```text
HOST       SID      STATE    IDLE    TMUX                           FOLDER               TOPIC
laptop     9eaf6b3c working  0m      sj-claude-widget-api*          widget-api           Retry backoff fix
laptop     7499b331 idle     4h35m   sj-claude-widget-api-2         widget-api           Rate limiter tests
nas        8051500c idle     4h24m   as of 18:00                    infra                Cert renewal
laptop     f7b8250f reaped   1h29m   -                              docs-site            Docs rewrite
* attached   as of: a relayed snapshot from that host's last publish, its process not checked

stopped by sj-reap (its screen was saved first):
  2026-11-14 20:55 f7b8250f sj-claude-docs-site          idle 1d6h                sj resume f7b8250f
```

States: `working` (mid-turn), `waiting` (at a permission prompt), `idle` (its turn is over), `ended`
(closed cleanly), `exited` (the process went without saying so, or its pane is held open after a
crash), `reaped` (stopped by [the reaper](#stray-agents-are-reaped)). Rows from this machine come
from the harness's process registry and tmux, as `sj-reap.sh` reads them. Rows from other machines
come from the leases they relay into the archive with each publish, the ones `/sjview` shows, so they
say **as of** when that host last published: sj can't ask a process on another machine whether it
is still there. A machine with no filesystem view of the archive (`rsync-wg`) shows only itself.
Ended and exited sessions are listed for a day (`SCRUBJAY_SJ_RECENT`, seconds).

`sj resume <sid8>` takes the first of these that applies:

1. **Running here in tmux:** it attaches. A fresh resume would load the conversation into a second
   process, and the two would diverge.
2. **Running on another machine** (its last relayed lease says so): it asks whether to attach there
   over ssh or hand it off anyway, warning that the copy there won't see the new turns.
3. **Stopped, transcript here:** `cd <its folder> && claude --resume <sid>`.
4. **Not on this machine:** the [cross-machine hand-off](handoff.md), `claude resume <sid>`.

It won't start a second copy of a live session without `--force`, and that includes one running here
outside tmux, in a plain terminal you can't attach to. An ambiguous prefix lists the candidates.

**Other machines are reached by their SSH alias.** When the scrubjay host name is also a `Host`
alias in `~/.ssh/config`, that works as it is. Otherwise name it, e.g.
`SCRUBJAY_SSH_HOSTS="nas=nas-lan laptop=laptop.wg"` in `~/.config/scrubjay/config`. With neither, sj
prints the command to run on that machine instead of guessing. Attaching there asks that machine's
own `sj where <sid>` which tmux session holds it, so it needs a current scrubjay there too.

What it wraps, if you'd rather type them: `tmux attach -t <name>`, `claude -c` / `claude --resume
<sid>`, `claude resume <sid>` and `/sjresume` (hand-off), and `sj-reap.sh ls` / `sj-keep.sh ls`
(what runs here). An `sj` command, alias or function of your own wins: the integration doesn't define
one then, and `bin/sj.sh` still works by path.

## Using it

Start an agent exactly as before:

```sh
cd ~/code/widget-api
claude                       # now inside tmux session sj-claude-widget-api
```

| To… | Do |
|---|---|
| leave it running on purpose | `Ctrl-b` then `d` (detach), or close the terminal |
| see what's running, here and elsewhere | `sj ls` |
| go back in | `sj attach sj-claude-widget-api` (or its sid8; plain `tmux attach -t …` works too) |
| switch between kept sessions while attached | `Ctrl-b` then `s`, pick one |
| scroll back through output | `Ctrl-b` then `[`, arrows or PgUp, `q` to leave (or turn the mouse on, below) |
| end it | quit the agent as usual; the session closes with it |

Things that are worth knowing:

- **Session names.** A session is named `sj-<harness>-<folder>`. A second agent in the same folder
  gets `-2`, `-3` …, never the first one's session. After a detach, the reattach command is
  printed.
- **Resuming offers the agent that is still running.** `claude -c`/`--continue`/`-r`/`--resume`,
  `opencode -c`/`--session` and `codex resume` first look for a detached session of that harness
  started in this folder. That is usually the agent you left, still working, so you are asked
  `attach to it instead of starting a second copy? [Y/n]`. Enter attaches. `n`, or no answer at
  all, starts a new session as before. A second copy would reload the conversation from disk,
  missing whatever the first one did after you left, and both would keep writing to the same
  transcript.
- **Only interactive launches are wrapped.** `claude -p`, `claude --bg`, `claude mcp …`,
  `opencode serve`, `opencode run`, `codex exec`, `--version` and other subcommands run directly.
  So does anything launched without a terminal (scripts, pipes, cron) or from inside tmux, so an
  existing tmux habit is left alone.
- **A second copy of a conversation is flagged at once.** Whenever a session starts, the
  SessionStart hook `hooks/dupe-guard.sh` checks whether the same conversation is still running in
  another process (a resume while the first copy ran on). If it is, you see where it runs and how to
  attach to it, and the agent is told to raise it before doing any work, because two copies diverge
  and redo each other's work. This covers every launch path, including plain terminals and IDEs, not
  only `sj-keep`'s own offer.
- **Your environment comes along.** The agent sees the variables of the shell you launched it
  from, even when the tmux server was started days earlier with different ones.
- **It never blocks a launch.** With no tmux installed, or a tmux that can't start a session, you
  get one line on stderr and the agent runs unprotected, as before.
- **Any other agent, by hand:** `~/.scrubjay/scrubjay/bin/sj-keep.sh -- pi`.

### Stray agents are reaped

A kept agent costs a few hundred MB for as long as it runs, also when you never come back to it, and
a small box that runs out of memory resets. So `bin/sj-reap.sh` runs from cron every 15 minutes
(onboarding installs it with `SCRUBJAY_KEEP` on; by hand: `sj-reap.sh install`) and stops strays:

| Stray | When |
|---|---|
| detached and idle | warned at 12 h (`reap.log`, once), stopped at 24 h |
| a duplicate copy of one conversation (a resume while the first copy ran on) | 30 min after that copy's last own activity; the attached copy, else one outside tmux, else the newest, is kept |
| idle while memory is short (RAM available < 15 % or swap > 70 % used) | at 12 h, oldest first, until it isn't |
| an empty pane: the agent already exited (an OOM killer, a crash) and sj-keep holds its last screen open for you to read | after 1 h without output (`SCRUBJAY_REAP_EMPTY_AFTER`); the screen goes to `~/.scrubjay/run/reaped/<session>-<time>.txt` first |

Before it stops one, it saves what only the running process holds:

1. The tmux pane's screen and scrollback, including a prompt you typed but never sent. It goes to
   `<sid>/reaped-<time>.txt` beside the transcript, so the relay carries it with the session.
2. It publishes the session the way `/sjlog` does, since SessionEnd won't fire.
3. It sends SIGTERM, then SIGKILL after 30 s, and closes the pane.
4. It writes a line to `~/.scrubjay/run/reap.log` with the command to resume. With
   `SCRUBJAY_REAP_NOTIFY=<command>` set, that command gets the same line.

Never stopped: anything outside an `sj-*` session, an attached session, a turn in progress, a
permission prompt, a background shell still running, or a session whose transcript, subagents or
background tasks were written to recently. Idle time counts from the transcript's last *record*, not
the file's mtime, which other tools touch.

```sh
~/.scrubjay/scrubjay/bin/sj-reap.sh ls             # every agent here: idle age and verdict
~/.scrubjay/scrubjay/bin/sj-reap.sh run --dry-run  # what the next run would do
```

`SCRUBJAY_REAP=warn` only logs. `off` turns it off.

### Optional: a friendlier tmux

tmux works without a config file. Two settings make it feel more like a normal terminal:

```sh
cat >> ~/.tmux.conf <<'EOF'
set -g mouse on              # scroll wheel and click-to-select, instead of Ctrl-b [
set -g history-limit 50000   # more scroll-back than the 2000-line default
EOF
```

If Shift+Enter doesn't insert a newline in Claude Code inside tmux, type `\` then Enter instead.

### The status bar

tmux's own bar says little about an agent: `[sj-claude-w` and `0:bash*` on bright green. scrubjay
ships one that says what the agent in the pane is doing, and what else runs in its project:

```text
 widget ⎇ main · a1b2c3d4 · ● working 2m   ┊  ◐ 9f8e7d6c feat/retry 5s · ○ 77aa0c1e gk 1m      Retry backoff · 18:40 · Mon 9 Nov · henpi
```

- **left:** this pane's session: its project (the git repository) ⎇ branch · session id · its state
  and since when. `●` working, `◐` waiting for your answer (a permission prompt), `○` idle.
- **then, after `┊`:** the project's other sessions on this machine, the most recent first. A
  session in a subfolder or another worktree of the repo is the same project; its branch is shown
  when it differs. One running in GreyKnight's agent pane says `gk`, in another Neovim `nvim`. More
  than fit: `+n`.
- **right:** the session's title, time, date and host. On a narrow terminal the bar drops things to
  fit, related sessions first, then the date.
- **a click on a related session** switches to its tmux pane (tmux 3.4 and later). **A click
  elsewhere on the left**, or prefix `S`, opens [the picker](#the-picker) in a popup (tmux 3.2 and
  later; before that, a menu of the project's live sessions). Clicks need `set -g mouse on`.

It is black and dim, and nothing on it stays put: the text drifts a cell every two minutes and its
grey breathes slowly, so an OLED screen doesn't burn it in. `SCRUBJAY_STATUS_DRIFT=off` keeps it
still; `SCRUBJAY_STATUS_MAX` (default 3) is how many related sessions it names.

`bin/onboard.sh` offers to add it; by hand, one line in `~/.tmux.conf`:

```sh
source-file "$HOME/.claude/hooks/../tmux/scrubjay.conf"   # tmux expands $HOME; with CLAUDE_CONFIG_DIR, its path
```

Where the information comes from: each harness's own registry of running sessions (Claude Code's
`~/.claude/sessions/`, via `bin/sj-live.sh`), the leases for the waiting state, and the process tree
for where a session runs. It is read at most every eight seconds, however many clients look.

### Remote Control for Claude

With `SCRUBJAY_CLAUDE_RC=on`, a Claude session kept in tmux starts with Remote Control, named
`<host> · <tmux session>`. It shows up in the Claude app under **Code**, where you can read it
live, answer its permission prompts and type to it. A phone push about it opens it there
([Tap to get back in](day-to-day.md#tap-to-get-back-in)). A launch that already passes
`--remote-control` or `--rc` is left as it is. Other harnesses, and Claude outside tmux, are not
touched.

It also sets `CLAUDE_CLIENT_PRESENCE_FILE` to a file that exists while a tmux client is attached.
Claude holds back its own pushes while that file exists, so if you turn them on (`/config`, "Push
when actions required"), they follow the rule scrubjay's push does: only when nobody is at the
terminal. Two global tmux hooks in slot 77 (`client-attached[77]`, `client-detached[77]`) keep the
file current, leaving your own hooks alone.

**What it costs:** whoever gets into your claude.ai account can steer these agents, with their
permissions. Turn on **Trusted Devices** in your claude.ai settings, so only phones and browsers you
have enrolled can view or steer a session, and protect the email or Google/Apple account you sign in
with. It needs a claude.ai login (Pro or above) on the host; with an API key or a `setup-token`
token, Claude starts the session without Remote Control. The conversation is also visible in
claude.ai's session list.

### Experimental: herdr-core (`hc`) instead of tmux

`SCRUBJAY_KEEPER=hc` keeps agents in terminals of [herdr-core](https://github.com/herdrdev/herdr-core)'s
`hc` instead of tmux sessions. tmux then is only where you look: a launch from inside tmux still goes to
hc, and `sj attach` shows the agent in the pane you are in.

```sh
echo ': "${SCRUBJAY_KEEPER:=hc}"' >> ~/.config/scrubjay/config
```

What changes:

- **One terminal per agent**, named like the tmux sessions (`sj-claude-<folder>`, lower case), labelled
  `sj.harness`, `sj.host`, and, from the session hooks, `sj.sid` and `sj.state` (`hc ls --label
  sj.sid=<id>` finds a conversation).
- **It survives the hc core.** Terminals are started with `--keep`. A small announcer beside the agent
  tells hc which conversation it holds, so when the core is lost (killed, crashed, upgraded) hc starts
  that conversation again with the harness's resume command, in its folder.
- **Attach with `sj attach <name|sid8>`.** hc doesn't say who is attached, so `sj attach` marks the
  terminal while you look; a push and the reaper treat a terminal marked that way as attached. A
  plain `hc attach` is not seen. Detach with hc's detach key (`ctrl+\` by default; set
  `detach_key = "ctrl+q"` in `~/.config/herdr-core/config.toml` where `\` needs AltGr). A terminal
  whose agent has ended is reported, not shown.
- **One copy per conversation.** `claude resume <sid>`, `claude --resume <sid>` and `sj resume` attach to
  a copy that still runs in a kept terminal instead of starting a second one.

- **They show in the Herdr app.** The app shows only terminals labelled `herdr.space`, so each kept agent
  gets one: a space per folder, named after it, with one tab per agent. Closing an agent's pane, tab or
  space in the app ends that agent. `SCRUBJAY_HC_APP=off` leaves them out of the app.

- **tmux shows, hc keeps.** The status bar finds an agent in the pane whose `sj attach` shows its
  terminal; the `sj` picker opens a terminal in a tmux window of its name (reusing one that is open),
  or attaches in place outside tmux.
- **A clean core.** Every terminal inherits the core's environment, and an hc call that finds no core
  starts one, so scrubjay calls hc without the calling agent's session variables. `/sjdoctor
  harnesses` fails a core started from inside an agent anyway (by hand); restart it from a plain
  shell with `hc server restart --fresh` (running agents stay). It also notes an hc other than the
  release scrubjay is tested with.

Not yet: Remote Control for kept Claude sessions stays tmux-only.

## Agents steering agents (`sj ctl`)

One agent can look after others on the same machine, by **session id**, never by tmux pane:

```sh
sj ctl ls                                 # live agents here: id, state, where they are kept, folder
sj ctl read <sid> [--lines N]             # its screen, or the last N lines of its history
sj ctl wait <sid> [--timeout S]           # until it stops working (default 180 s)
sj ctl send <sid> [--wait S] -- <text>    # a prompt, only while it is idle at its prompt
sj ctl interrupt <sid>                    # its stop key
sj ctl run [--cwd DIR] [--model M] [--settings FILE] [--permission-mode MODE] [--worktree] [--wait S] [--keep] -- <prompt>   # a task agent (below)
sj ctl claim <branch>                     # before a push: free, or whose it is (below)
sj stop <sid>                             # screen saved, session published, process stopped
```

`/sjctl` does the same from a session, and tells the agent the rules.

- **`sj ctl run` starts a task agent**, which cleans up after itself:
  - Started from inside hc, it is the caller's child (`--outlive-parent`): Herdr shows it under the
    caller's tab, where you can watch it.
  - The reaper stops it (screen saved, session published) once its turn has ended and it sat idle 30
    min (`SCRUBJAY_TASK_AFTER`), or at once when the session that started it is gone.
  - `--worktree` runs it in a new git worktree of the folder's repository, on its own branch. Stopping
    the task removes the worktree and branch, unless something in them is unsaved: uncommitted
    changes, or commits that are neither on the base nor pushed. Then they stay, and the reap log
    says where.
  - `--wait S` waits until its turn ends, prints its last reply and stops it: delegate, answer, done.
  - A turn its starter did not send means you took it over (typed into it in Herdr, or attached):
    from then on it is an ordinary kept agent. Watching does not count.
  - `--keep` starts an ordinary kept agent instead.
- **`sj ctl claim <branch>` comes before a push.** Exit 5 names the owner when another live agent's
  checkout of the same repository (any clone) is on the branch, another live task claimed it, or it is
  on origin or has an open pull request and the task did not create it. Otherwise exit 0, and a task
  records the claim, so its later pushes to the branch pass. Without a task record, a branch already on
  origin is never the caller's. In a task session a hook enforces it on every `git push`
  (`hooks/push-guard.sh`); a push inside a script or `bash -c` is not seen there.

- **A send is guarded.** It goes in only while the agent is at its prompt (hc's status `idle`, or
  `done` after a turn), and through hc's own guard, never `--force`: an agent that is working or
  stopped at a permission prompt refuses it (exit 9), and a send waits while a human is typing a
  draft into it. Sending and interrupting therefore need the hc keeper. Under
  tmux they are refused, because `tmux send-keys` would type into a permission dialog as readily as
  into a prompt.
- **A permission prompt is a human's.** No `sj ctl` command answers one or changes an agent's mode.
  Add these to `permissions.deny` in your data repo's `settings/settings.base.json` so the raw ways
  in are closed too, and allow `sj ctl` itself so steering doesn't prompt:

  ```json
  "allow": ["Bash(sj ctl:*)", "Bash(sj stop:*)", "Bash(sj ls)", "Bash(hc ls:*)", "Bash(hc get:*)", "Bash(hc read:*)"],
  "deny":  ["Bash(hc keys:*)", "Bash(hc send:*)", "Bash(hc interrupt:*)", "Bash(hc kill:*)", "Bash(hc machine:*)", "Bash(tmux send-keys:*)"]
  ```

  A deny wins over any allow. The rules are yours to add: scrubjay doesn't widen an agent's
  permissions on its own.
- **`sj stop` is the reaper's stop** (`sj-reap.sh stop`): the screen is saved beside the transcript,
  the session is published, the process is stopped and its kept place closed. It refuses an agent
  that is working or has someone attached, and an agent never stops, sends to or interrupts itself.
- **This machine only.** An agent on another host is reached on that host.

## Limits

- **It protects against the terminal going away, not the machine.** A reboot, power cut or a
  laptop going to sleep still stops the agent. For agents that must outlive you closing a laptop,
  run them on a machine that stays up and reach it over SSH. That's the case this is built for.
- **HPC clusters:** a login alias often round-robins between several login nodes. tmux sessions
  live on the node that started them, so reattach with that node's own name. Some clusters also
  kill long-running processes on login nodes; check the site's policy.
- **Harness-native alternatives exist for one harness each:** `claude --bg` plus `claude attach`,
  and `opencode serve` plus `opencode attach`. They work alongside this, and `sj-keep` leaves them
  alone (they're never wrapped).
