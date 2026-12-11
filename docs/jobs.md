# Jobs

A job is an agent that starts on its own on a schedule, does one piece of work, and stops. Every run
is an ordinary session. It is relayed, catalogued and shown in `/sjview` like a session you started
yourself, and it also leaves a **run record** that says how it went.

```sh
sj job list                     # every job, the host that runs it, when
sj job run <name> --dry-run     # the exact command a run starts
sj job run <name>               # one run now
sj job status                   # how each job's last run went, and when the next one is
sj job log <name> [<run-id>]    # a run's record
sj job install                  # systemd user timers for this host's jobs
```

`/sjjob` does the same from a session. There, `run` starts in the background, so it outlives the
session and inherits none of its environment.

## The spec

A spec is authored config, so it lives in the data repo as `jobs/<name>.toml` and reaches every
machine. Each spec names the **one host** that runs it, and every other host ignores it.

```toml
name    = "daily-report"                  # = the file name
host    = "nas"                           # the one machine that runs it
cwd     = "~/code/project"                # where the agent starts
harness = "claude"                        # claude only, for now
model   = "claude-opus-5-5"
effort  = "medium"                        # low | medium | high | xhigh | max
when    = "Mon..Fri *-*-* 05:30:00"       # systemd OnCalendar
timeout = "120min"                        # s, min or h; per claude call
prompt  = "/daily-report"                 # a slash command keeps the work in the project
profile = "profiles/daily-report.json"    # settings for the run, relative to jobs/
pre     = ["git -C {cwd} pull --ff-only"] # run first, in cwd; one failing fails the run
notify  = "{cwd}/scripts/job-notify.sh"   # gets the run record on stdin, after every run (default below)
on_failure = "/incident-report daily-report" # a fresh session after a failed or timed-out run
enabled = true                            # false: install skips it
args    = "<pr number>"                   # what a run takes: fills {{args}} in the prompts

[[turns]]                                 # optional follow-ups, same session (--resume)
prompt  = "Check what you made against the brief, and fix what does not match."
```

`~` and `{cwd}` expand. `{{args}}` in a prompt (the job's, a turn's, a step's) becomes the run's
arguments, `sj job run <name> -- <args>`, and is empty without them; `pre`, `notify` and `on_failure`
never get them, since they are shell. A spec that does not read is refused with every problem named
(`sj job show <name>`). Unknown keys count as problems.

## What a run does

1. It refuses unless the spec's `host` is this machine.
2. It takes the job's lock. If an earlier run is still going, this run is recorded as
   `skipped: overlap` and no second agent starts.
3. It runs `pre`, then
   `claude -p --session-id <uuid> --model … --effort … --settings <profile> --permission-mode dontAsk --output-format stream-json --verbose "<prompt>"`
   under the timeout, then each `[[turns]]` prompt with `--resume <uuid>`.
4. It writes the record. If the run failed or timed out and the spec has `on_failure`, it starts
   that prompt in a **new** session (the run's own may be dead), still under the lock, with a timeout
   of 30 minutes (`SJ_JOB_ONFAIL_TIMEOUT`, in seconds). That session also sees
   `SCRUBJAY_FAILED_RECORD` and `SCRUBJAY_FAILED_STREAM`, and the run's `pre.log` and `stderr.log` are
   in `$SCRUBJAY_JOB_DIR`. Its outcome joins the record as `on_failure`. A skipped run starts none.
5. It relays the record and pipes it to `notify` ([Notify](#notify)).

The agent sees `SCRUBJAY_JOB`, `SCRUBJAY_RUN`, `SCRUBJAY_TRIGGER` (`manual` or `schedule`) and
`SCRUBJAY_JOB_DIR`, a scratch folder for this run. Phone pushes and the bell are off for it, because
`notify` is how a job reports.

## Notify

After every run, the record goes on stdin to the first of:

1. the spec's `notify`, a command run in the job's folder (`notify = "off"`: nothing);
2. `jobs/notify.sh` in the data repo, your default for every job;
3. the built-in, `sj-notify.sh job`: a push through your [ntfy server](day-to-day.md#notifications).

The built-in pushes a failed or timed-out run, and an ok run whose last reply has a URL in it. It
never pushes a skipped one. The push says the job, the outcome and the host, then the reason, the
PR (else the first URL, else the reply's first line), what the `on_failure` session found, and
`sj job log <job> <run>`. A tap opens the URL. In quiet hours it still goes out, at low priority and
without a sound. Without a push server it does nothing.

`notify` gets the job's environment, without the push and bell switches the agent runs with. It has
two minutes. Its output goes to `notify.log` beside the records.

## Permissions

`--permission-mode dontAsk` holds for every run: a tool call the settings do not allow is denied,
never asked about. That applies even when your own settings default to `auto` or `acceptEdits`.
`bypassPermissions` cannot be set. Claude Code still lets a few read-only commands through (`date`,
`ls` and the like). A tool the profile denies outright (`"deny": ["Bash"]`) is removed from the run,
so calls to it never show up as denied.

The profile is a settings file that is added to your user settings, not swapped in for them. Your
user settings stay loaded because scrubjay's own hooks live there. So:

- An `allow` in your user settings also allows that call in a job. Narrow the job with `deny`
  rules in its profile, because a deny wins over any allow.
- Put the real limits where the agent cannot reach them: the service the job talks to should give
  the job's credentials only the access the job needs.

Every call the profile denied is listed in the record (`denied`) and in `/sjview`. That is how you
find a gap in the allow-list after the first runs.

## Run records

`~/.scrubjay/run/jobs/<job>/<run-id>.run` on the runner. They are relayed with the transcripts to
`<archive>/<host>/jobs/<job>/`, with the raw stream-json next to them as `<run-id>.stream` (and
`<run-id>.on_failure.stream` when an `on_failure` session ran).

| field | |
|---|---|
| `status` | `ok`, `failed`, `timeout` or `skipped` |
| `reason` | why it is not `ok` |
| `start`, `end`, `trigger` | |
| `sessions`, `exit_codes` | one per claude call |
| `result` | the last reply |
| `usage` | summed over the calls |
| `cost_usd` | each session's last running total, summed over sessions |
| `denied` | tool calls the settings refused |
| `stderr` | the last 2 KB |
| `on_failure` | only after an `on_failure` session: its `session`, `status`, `exit_code` and last reply (`result`) |

Status is `failed` when claude reports an error result, whatever its exit code was. The extension is
`.run`, not `.json`, because the archive tools read `.json` files as transcripts.

## The job log

`<archive>/<host>/jobs/jobs.log` has one line per run: when it ended, job, run id, status, how long
it took, why it was not `ok`, and its session. Each run's own output (what `pre` printed, claude's
stderr, the `on_failure` session's stderr) is `<job>/<run-id>.log`, beside its record. The runner
keeps both under `~/.scrubjay/run/jobs/` too. `/sjdoctor` names the log's path.

Each run deletes that job's runs older than `SCRUBJAY_JOB_KEEP_DAYS` (30), and their lines in the log.
It does this on the runner, and also in the archive when that is a folder on the runner (the `local`
backend). A receiver reached over the network keeps what it was sent; prune it there if needed. A
failed last run is a ✗ in `/sjdoctor` for a day, then a note.

The catalogue row of a run carries `job=`, `run=` and `trigger=`, and is titled
`<job> · <date>` instead of by a model.

## Scheduling

`sj job install` writes `~/.config/systemd/user/scrubjay-job-<name>.{service,timer}` for every
enabled job whose host is this machine, enables the timers, and removes the units of jobs that are
gone, disabled or moved to another host. Run it again after you change a spec's `when`. The unit
has no start timeout of its own: the runner times each claude call, so the record is always written.
Timers are `Persistent`, so a run missed while the machine was off happens at the next boot.

User timers only fire while your user manager runs. Enabling linger once keeps it running with
nobody logged in, and needs root:

```sh
sudo loginctl enable-linger "$USER"
```

`/sjdoctor jobs` checks each job on this host: the spec reads, the timer is installed and enabled,
linger is on, and how the last run went.

## In the viewer

**Jobs** in `/sjview` lists each job with its host, schedule and next run, then its last 30 runs.
Each run shows its status, duration and reason, the start of its last reply, any denied calls, and
links to its sessions. The **job** filter limits the map to the sessions a job started.

## Workflows

A job with `[[steps]]` is a workflow: one `task` step, then at most one `review` step. `bin/sj-flow.sh`
coordinates them; `sj job run <name>` starts one, and a job without `when` runs only by hand.

```toml
name = "readme-intel"
host = "henpi"
cwd = "~/code/intel_platform"
coordinator_model = "claude-sonnet-5-5"   # decides the task agent's questions
max_rounds = 2                            # review rounds before the person decides
escalate = ["publishing a release"]       # added to the list below
timeout = "60min"                         # the whole run's budget

[[steps]]
role = "task"
worktree = true
timeout = "30min"                         # per turn
max_turns = 6                             # replies, before the person decides
profile = "profiles/readme.json"          # its settings; the rest is denied (permission_mode)
skill = "readme"                          # = prompt "/readme check"
prompt = "check"

[[steps]]
role = "review"
model = "claude-sonnet-5-5"
prompt = "Review this pull request against the task."
```

- **Task:** a kept task agent (`sj ctl run`), so it can be watched and steered. It runs on the step's
  `model` and `profile`, else the job's. With a profile, it runs in the job's `permission_mode`
  (default `dontAsk`): what neither the profile nor your settings allow is denied, so it never stops at a prompt.
  Without one, it has your usual permissions and a prompt escalates the run. `skill` is a slash
  command; `prompt` is then its argument. The coordinator and the reviewer see only that `/skill args` line, not the skill's text: say in `prompt` what done looks like. Its prompt ends with the working rules: what it must never do itself, and that every reply ends with `STATUS: done`,
  `STATUS: question <q>` or `STATUS: blocked <why>`, after the URL of any pull request it made.
- **Questions:** a short `claude -p` answers them, or escalates when the answer touches the list:
  merging, pushing to a branch the agent did not create, secrets, deleting, anything irreversible or
  seen outside the repository besides its own pull request.
- **Collisions:** the working rules make the task agent run `sj ctl claim <branch>` before every push,
  and report a refusal as `STATUS: question collision: …`. A hook enforces it (`hooks/push-guard.sh`):
  in a task session, a `git push` to a branch the claim refuses is denied, and so are deleting a remote
  branch, pushing tags, `--all` / `--mirror` and `gh pr merge`. A collision always goes to you, never to
  the model. Before the review, the coordinator claims the pull request's branch for the task agent
  itself: a branch another agent works on or the task did not create ends the run as `escalated`.
- **Review:** a fresh, read-only `claude -p` on the step's `model`, else the job's, that ends with `VERDICT: approve` or `VERDICT: changes <what>`. Changes go back to the task agent. It never inherits
  the job's `profile`: only its own, which adds to its read-only tools.
- **Budget:** the job's `timeout` covers the whole run: the review, the coordinator's decisions and
  the CI wait get only what is left of it. The task step's `max_turns` caps its agent's replies. Over either, the task agent is stopped (interrupted first if it is working) and the run
  escalates: *budget hit, max_turns = 6 reached*. `sj resume <sid>` goes on from where it stopped.
- **Escalated:** the run ends with status `escalated` and the question as its reason, pushed to you
  like any job result; `/sjdoctor` lists it. An approved review ends there too: *merge #N?*, once
  the pull request's CI checks are done (up to `SCRUBJAY_FLOW_CI_WAIT`, 10 min). Failing checks, or ones
  still running, are named in the question: *approved by review, but CI fails: test: merge #N
  anyway?* A task agent left waiting for you is no longer stopped when idle.

The record's `flow` holds every step, reply, decision and verdict.

### The editor

`/sjview` → **Jobs** → **Open workflow** (or **New workflow**) edits a workflow without touching TOML:

- **Steps:** the workflow as a strip of cards: trigger, task agent, review, you, with the decider under
  the task. A card opens its fields: the trigger holds the job's (folder, host, `when`, budget, `args`),
  the task agent its prompt, skill, model, tools, `max_turns` and worktree, the review its prompt and
  extra tools. The decider and coordinator are fixed; only `coordinator_model` and `escalate` change.
- **Tools:** the profile of the selected agent, as rules you add, remove or move between allowed and
  denied. A profile other jobs use says so, and saving it asks whether to change it for all of them;
  **Copy for this workflow** makes it this one's own instead. Rules that get around a deny (an
  interpreter, a shell, curl to any URL) are marked. **Refused in recent runs** lists the rules the last
  runs would have needed, to allow with one click. **Would this run?** checks a command line against
  the profile you are editing, merged with your settings and the project's, and says for each part of
  a chain which rule decided, or what Claude Code checks beyond the rules (a path outside the folder,
  a variable).
- **Timeline:** a run's events as lanes (coordinator, task agent, decider, review, you), or the flow in
  general before the first run.

It writes the TOML and JSON your editor would, with two limits: only the comment block at the top survives
a save (the page says how many others it would drop), and a profile save changes only `allow` and `deny`,
keeping the rest of the file. A spec the runner would refuse is not saved; a new workflow or a copied
profile never replaces an existing file; a file changed on disk since you opened it (a sync's pull) is
not overwritten. A save is committed and pushed like any data-repo change. The page holds
no logic of its own: reading, checking and writing are `sj job edit show|save|profile-save|perm`
(`bin/sj-flowedit.py`), so any other front end, such as a desktop app, gets the same.

### From Claude Code: `/flow-<name>`

Every workflow this host runs gets a slash command, so typing `/flow-` lists them with their
`description`, and `args` as the hint. `/flow-review-pr 166` starts the run in the background, like
`/sjjob run`, with `166` as `{{args}}`. The commands are written by each sync (`sj job skills`, called from
`claude-sync.sh`) to `~/.scrubjay/run/skills/` and linked into `~/.claude/skills/`, so a new or deleted
spec shows up at the next session start. Only you can start one: Claude never loads them on its own
(`disable-model-invocation`), because loading one starts an unattended run. The command itself is one
fixed `sj job run --detach <name>`, the only tool the skill allows; Claude adds your arguments as one
quoted word, so a `#` or a `'` in them reaches the prompt as typed.

`/sjflow <what you want done>` goes from words to a workflow. If one fits, it gives you the
`/flow-<name> <args>` line to type. If none does, it drafts a spec with no `when`, plus a profile copied
from a template (`read-only`, `repo-pr`, `web-research`, in the app's `skeleton/data/jobs/profiles/`) and
narrowed, and checks it with `sj job show`. It never starts a run.

## Later

- **Usage windows.** Plan limits come in rolling 5-hour windows. With `when = "next-window"`, a
  job waits in a queue until a new window opens or the current one has room. An optional cheap
  "opener" job lines windows up with the day, and per-job budgets keep batch work from using up
  interactive capacity.
- **Several agents.** `[[agents]]` stages share `$SCRUBJAY_JOB_DIR`, either in order or in parallel
  with a join step. A long task carries on in a successor session from a hand-off note. The viewer
  then shows a run's agents in order.
