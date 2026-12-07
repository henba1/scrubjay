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

[[turns]]                                 # optional follow-ups, same session (--resume)
prompt  = "Check what you made against the brief, and fix what does not match."

[[steps]]                                 # optional: more sessions after this one (Steps, below)
id      = "review"
prompt  = "Review the drafts in {cwd}/out against the brief."
```

`~` and `{cwd}` expand. A spec that does not read is refused with every problem named
(`sj job show <name>`). Unknown keys count as problems.

## What a run does

1. It refuses unless the spec's `host` is this machine.
2. It takes the job's lock. If an earlier run is still going, this run is recorded as
   `skipped: overlap` and no second agent starts.
3. It runs `pre`, then
   `claude -p --session-id <uuid> --model … --effort … --settings <profile> --permission-mode dontAsk --output-format stream-json --verbose "<prompt>"`
   under the timeout, then each `[[turns]]` prompt with `--resume <uuid>`.
4. It runs the `[[steps]]`, if any ([Steps](#steps)).
5. It writes the record. If the run failed or timed out and the spec has `on_failure`, it starts
   that prompt in a **new** session (the run's own may be dead), still under the lock, with a timeout
   of 30 minutes (`SJ_JOB_ONFAIL_TIMEOUT`, in seconds). That session also sees
   `SCRUBJAY_FAILED_RECORD` and `SCRUBJAY_FAILED_STREAM`, and the run's `pre.log` and `stderr.log` are
   in `$SCRUBJAY_JOB_DIR`. Its outcome joins the record as `on_failure`. A skipped run starts none.
6. It relays the record and pipes it to `notify` ([Notify](#notify)).

The agent sees `SCRUBJAY_JOB`, `SCRUBJAY_RUN`, `SCRUBJAY_TRIGGER` (`manual` or `schedule`) and
`SCRUBJAY_JOB_DIR`, a scratch folder for this run. Phone pushes and the bell are off for it, because
`notify` is how a job reports.

## Steps

`[[steps]]` turns a job into a small pipeline. Each step is a **fresh** session (`claude -p`, same
model, profile and permission mode), started in `cwd` once the steps it depends on have finished.
`main` is the job's own prompt with its turns.

```toml
[[steps]]
id         = "review"                     # lower-case, digits, '-'; not "main"
prompt     = "Review what {cwd} holds."
depends_on = ["main"]                     # the default
when       = "success"                    # success (the default) | failure | always
timeout    = "30min"                      # the default is the job's

[[steps]]
id         = "fix"
prompt     = "Fix what the review found."
depends_on = ["review"]
when       = "failure"                    # only when review failed or timed out

[[steps]]
id         = "report"
prompt     = "Write up the run."
depends_on = ["review", "fix"]
when       = "always"
```

- Steps whose dependencies have all finished run **side by side**. The next wave starts when the
  whole wave has finished.
- `when` is checked against a step's dependencies. `success` needs all of them `ok`. `failure`
  needs one of them `failed` or `timeout`. A step that does not run is `not_run` and counts as
  finished, so an `always` step after it still runs.
- Steps share `$SCRUBJAY_JOB_DIR` for hand-offs. Each also sees `SCRUBJAY_STEP` (its id) and
  `SCRUBJAY_JOB_SESSION` (its own session id).
- A step that fails makes the run `failed` (or `timeout`), with `reason: step <id>: …`, even when
  a `failure` step has handled it. `on_failure` and `notify` follow from that.
- An unknown dependency or a circle refuses the spec. `sj job run <name> --dry-run` shows the steps
  in an order that runs.

Steps are plain processes under every keeper. A step has no prompt to answer and no screen to keep.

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
`<run-id>.on_failure.stream` when an `on_failure` session ran, `<run-id>.step-<id>.stream` for each
step that ran).

| field | |
|---|---|
| `status` | `ok`, `failed`, `timeout` or `skipped` |
| `reason` | why it is not `ok` |
| `start`, `end`, `trigger` | |
| `sessions`, `exit_codes` | one per claude call |
| `result` | the last reply: the last step's that had one, else the job's own |
| `usage`, `cost_usd` | summed over the calls. `cost_usd` is Claude Code's figure at API prices: billed only when `billing` is `api` |
| `billing`, `api_key_source` | `subscription` when claude ran on the claude.ai login (key source `none`: the run counts against the plan's usage limits, nothing is billed), `api` when it used an API key (`ANTHROPIC_API_KEY`, `apiKeyHelper`, a Console login), with the sources claude named |
| `denied` | tool calls the settings refused (with `step` when a step made them) |
| `stderr` | the last 2 KB |
| `steps` | with `[[steps]]`: each step's `id`, `status` (`ok`, `failed`, `timeout`, `not_run`), `reason`, `session`, `start`, `end`, `result`, `cost_usd` |
| `on_failure` | only after an `on_failure` session: its `session`, `status`, `exit_code` and last reply (`result`) |

Status is `failed` when claude reports an error result, whatever its exit code was. The extension is
`.run`, not `.json`, because the archive tools read `.json` files as transcripts.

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

## Later

- **Usage windows.** Plan limits come in rolling 5-hour windows. With `when = "next-window"`, a
  job waits in a queue until a new window opens or the current one has room. An optional cheap
  "opener" job lines windows up with the day, and per-job budgets keep batch work from using up
  interactive capacity.
- **Long steps.** A long task carries on in a successor session from a hand-off note. The viewer
  shows a run's steps in order.
