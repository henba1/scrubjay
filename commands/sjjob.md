---
description: scrubjay — scheduled agent runs (jobs): list them, see how the last runs went, start one now
argument-hint: "[list | status [name] | log <name> [run-id] | run <name> [--dry-run] | show <name>]"
allowed-tools: Bash(bash:*), Bash(echo:*)
---
!`bash "$(cd -P "$(dirname "$(readlink ~/.claude/hooks/sync-session.sh || echo ~/.claude/hooks/sync-session.sh)")/.." && pwd)/bin/sj-job.sh" slash $ARGUMENTS </dev/null 2>&1; echo "exit: $?"`

The user asked about their **scrubjay jobs**: agents that start on their own from a spec in the data
repo's `jobs/`. The command above already ran (`status` when no argument was given; `run` starts the
run in the background and prints its run id). Show its output as it is, and add at most a line or two:

- A run whose status is `failed` or `timeout`: name its reason and suggest `/sjjob log <name>`.
- A record with `denied` entries: those are tool calls the job's profile refused. Say which, and that
  the fix is in the profile (`jobs/profiles/…`), not in the prompt.
- `run <name>` starts a real run, which uses plan usage and does whatever the job's prompt does. When
  the user asked for one, it has already started above, detached from this session. `/sjjob status`
  or `/sjjob log <name>` shows how it went. Do not start one they did not ask for. Offer `--dry-run`
  if they only want to see the command.

Each run is an ordinary archived session: `/sjget <session>` pulls one into context, and `/sjview`
shows them under **Jobs**. Installing timers (`sj job install`) and turning on linger
(`sudo loginctl enable-linger`) are for the user to run. Do not run them from here.
