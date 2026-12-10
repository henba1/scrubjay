---
description: scrubjay — from words to a workflow: name the one that fits, or draft a new one (TOML + profile)
argument-hint: "<what you want done>"
allowed-tools: Bash(bash:*), Bash(echo:*)
---
!`bash "$(cd -P "$(dirname "$(readlink ~/.claude/hooks/sync-session.sh || echo ~/.claude/hooks/sync-session.sh)")/.." && pwd)/bin/sj-job.sh" flows </dev/null 2>&1`

The user wants: **$ARGUMENTS**

Above are this host's workflows (`/flow-<name> <args>`, then the description), the app (`app:`),
where specs live (`jobs:`) and the profile templates (`templates:`). Do one of two things.

**Route.** If a workflow fits, name it and give the exact line to type, e.g. `/flow-review-pr 166`.
Do not start it yourself: no `sj job run`, no `/flow-…`. A run is unattended, so the person starts it.

**Draft.** If none fits, or they ask for a new one, write a spec for them to check (docs: Jobs → Workflows):

- `<jobs>/<name>.toml`: `name` (= file name), `description` (one line: it becomes the `/flow-` menu
  entry), `host` (the one above), `cwd`, a `timeout` for the whole run, and no `when`: a new workflow
  runs only by hand. If it takes an input, set `args` to its hint and use `{{args}}` in the prompt.
- `[[steps]]`: one `task`, then at most one `review`. The task prompt says what done looks like;
  `skill` names a slash command if the project has one. Add `max_turns` to bound it.
- Tools: copy the closest template (`read-only`, `repo-pr`, `web-research`) to
  `<jobs>/profiles/<name>.json`, set it as the step's `profile`, and narrow it to what the task needs.
  Never edit a profile another job uses. Rules match the start of each command, separately for each
  part of a chain (`&&`, `;`, `|`), and anything unmatched is refused without asking: allow the plain
  commands the task needs, and say in the prompt "one plain command per Bash call". Avoid `python3`,
  `node`, `bash -c` and curl to any URL unless the task needs them: each gets around a deny.
- Check it: `bash <app>/bin/sj-job.sh show <name>` must read without errors.

Show the person both files and what the run may do. Commit them to the data repo only once they agree.
Then `/sjsync` (or the next session) adds `/flow-<name>`, and `sj job run <name> --dry-run` shows the
command first.
