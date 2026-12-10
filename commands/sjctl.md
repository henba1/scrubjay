---
description: scrubjay — steer another agent on this machine: list, read its screen, wait, send a prompt, interrupt, start, stop
argument-hint: "[ls | read <sid> [--lines N] | wait <sid> | send <sid> -- <text> | interrupt <sid> | run [--cwd DIR] -- <prompt> | stop <sid>]"
allowed-tools: Bash(bash:*), Bash(echo:*)
---
!`bash "$(cd -P "$(dirname "$(readlink ~/.claude/hooks/sync-session.sh || echo ~/.claude/hooks/sync-session.sh)")/.." && pwd)/bin/sj.sh" ctl ${ARGUMENTS:-ls} </dev/null 2>&1; echo "exit: $?"`

The user asked about **other agents on this machine** through `sj ctl`. The command above already ran
(`ls` when no argument was given). Show its output as it is, and add at most a line or two.

What `sj ctl` is: a policy over the keeper (`SCRUBJAY_KEEPER`), addressed by **session id** (8
characters will do), never by tmux pane. From a session you drive it with the same commands, as
`sj ctl …` in a shell:

| | |
|---|---|
| `sj ctl ls` | live agents here: id, state (working / waiting / idle), the kept session, folder |
| `sj ctl read <sid> [--lines N]` | its screen, or the last N lines of its history |
| `sj ctl wait <sid> [--timeout S]` | until it stops working (default 180 s) |
| `sj ctl reply <sid> [--wait S] [--since T]` | until its turn ends, then that reply (exit 3: a permission prompt; 4: still working) |
| `sj ctl send <sid> [--wait S] -- <text>` | a prompt, only while it is idle at its prompt (hc keeper) |
| `sj ctl interrupt <sid>` | its stop key (hc keeper) |
| `sj ctl run [--cwd DIR] [--model M] [--settings FILE] [--permission-mode MODE] [--worktree] [--wait S] -- <prompt>` | a task agent starting on that prompt (on model M, with a settings profile, if given; never `bypassPermissions`): stopped and cleaned up once done (idle 30 min, or you are gone); `--worktree` gives it its own git worktree, `--wait` returns its last reply and stops it |
| `sj ctl claim <branch> [--cwd DIR]` | before any push: exit 0 when the branch is free or this task's own; 5 and its owner when another agent, task or pull request has it. Refused: don't push, ask |
| `sj stop <sid>` | screen saved, session published, process stopped — never a working or attached one |

Rules you keep, whatever the user's wording:

- **Never answer another agent's permission prompt or change its mode.** `sj ctl` has no command for
  it, and `hc keys`, `hc send`, `hc interrupt`, `hc kill` and `tmux send-keys` are denied in the
  settings. A `waiting` agent is waiting for a **human**: say so and tell the user which session
  (`sj attach <sid8>`). Don't look for another way in.
- A send that comes back `not idle at its prompt` (exit 9) is the guard working. Wait
  (`sj ctl wait <sid>`) and send again, or leave it.
- Read before you send: `sj ctl read <sid>` shows what the agent is doing. Don't send into a
  conversation you haven't looked at, and say in the prompt who is asking ("from session <your sid8>").
- Sending, interrupting and stopping need the hc keeper (`SCRUBJAY_KEEPER=hc`). Under tmux, `ls`,
  `read`, `wait`, `run` and `stop` work and `send` / `interrupt` are refused: tmux cannot tell an
  idle prompt from a permission dialog.
- Without a shell, the sjmcp tools `sj_live` (who is waiting/working where) and `sj_jobs` (how the
  scheduled runs went) show the same picture, read-only.
- `sj ctl` acts on this machine only. An agent on another host is reached there (`ssh <host> sj ctl …`)
  — ask the user before you do that.
