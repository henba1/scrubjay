#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Jobs (bin/sj-job.sh): a spec is read one way and checked, a run builds the command the docs promise,
# never runs elsewhere or twice at once, and leaves a record that says what happened, relayed beside
# the transcripts. The agent is a fake claude speaking stream-json.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
need_cmd python3 "jobs" || { finish; exit $?; }
python3 -c 'import tomllib' 2>/dev/null || { skip "jobs" "python3 has no tomllib (3.11+)"; finish; exit $?; }

J="$APP/bin/sj-job.sh"
jobs="$SCRUBJAY_DATA/jobs"; mkdir -p "$jobs/profiles" "$SANDBOX/work"
echo '{"permissions":{"allow":["Read"],"deny":["Bash(git push:*)"]}}' > "$jobs/profiles/p.json"
cat > "$jobs/daily.toml" <<EOF
name    = "daily"
host    = "testhost"
cwd     = "$SANDBOX/work"
model   = "claude-opus-5-5"
effort  = "medium"
when    = "Mon..Fri *-*-* 05:30:00"
timeout = "2min"
prompt  = "/daily-outreach"
profile = "profiles/p.json"
pre     = ["echo pre-ran > {cwd}/pre.txt", """if true; then
  echo multi >> {cwd}/pre.txt
fi"""]
notify  = "cat > $SANDBOX/notified.json"
on_failure = "/incident-report job-failure {cwd}"
[[turns]]
prompt  = "Re-check the batch in {cwd}."
EOF

# The fake agent: logs its argv and the job env, then answers in stream-json. STUB_JOB picks how.
mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SANDBOX/claude.calls"
printf 'job=%s run=%s trigger=%s dir=%s push=%s parent=%s failed=%s fstream=%s\n' "${SCRUBJAY_JOB:-}" "${SCRUBJAY_RUN:-}" "${SCRUBJAY_TRIGGER:-}" "${SCRUBJAY_JOB_DIR:-}" "${SCRUBJAY_PUSH:-}" "${CLAUDECODE:-}${CLAUDE_CODE_SESSION_ID:-}" "${SCRUBJAY_FAILED_RECORD:-}" "${SCRUBJAY_FAILED_STREAM:-}" >> "$SANDBOX/claude.env"
[ -n "${SCRUBJAY_FAILED_RECORD:-}" ] && STUB_JOB="${STUB_ONFAIL:-ok}"   # the on_failure session
sid=""; prev=""; for a in "$@"; do case "$prev" in --session-id|--resume) sid="$a" ;; esac; prev="$a"; done
case "${STUB_JOB:-ok}" in slow) sleep 30 ;; fail) echo boom >&2; exit 3 ;; esac
echo '{"type":"system","subtype":"init","session_id":"'"$sid"'"}'
err=false; [ "${STUB_JOB:-}" = error ] && err=true
echo '{"type":"result","subtype":"success","is_error":'"$err"',"num_turns":4,"duration_ms":1200,"result":"'"${STUB_RESULT:-Made 2 drafts.}"'","session_id":"'"$sid"'","total_cost_usd":0.5,"usage":{"input_tokens":100,"output_tokens":20},"permission_denials":[{"tool_name":"Bash","tool_input":{"command":"git push"}}]}'
EOF
chmod +x "$SANDBOX/stubbin/claude"
export PATH="$SANDBOX/stubbin:$PATH"

section "a spec is read, checked and expanded"
spec="$(. "$APP/bin/lib.sh"; sj_job_get daily)"
check "it reads"                     test -n "$spec"
assert_eq "timeout in seconds"       "120" "$(jq -r .timeout_s <<<"$spec")"
assert_eq "profile is relative to jobs/" "$jobs/profiles/p.json" "$(jq -r .profile <<<"$spec")"
assert_eq "{cwd} expands in pre"     "echo pre-ran > $SANDBOX/work/pre.txt" "$(jq -r '.pre[0]' <<<"$spec")"
assert_eq "turns are prompts"        "Re-check the batch in $SANDBOX/work." "$(jq -r '.turns[0]' <<<"$spec")"
assert_eq "dontAsk by default"       "dontAsk" "$(jq -r .permission_mode <<<"$spec")"
printf 'name="bad"\nhost="testhost"\ncwd="/x"\nwhen="daily"\nprompt="p"\npermission_mode="bypassPermissions"\ntimeout="soon"\ncolour="red"\n' > "$jobs/bad.toml"
err="$(. "$APP/bin/lib.sh"; sj_job_get bad 2>&1 >/dev/null)"
assert_contains "bypassPermissions is refused" "$err" "never bypasses"
assert_contains "a bad timeout is named"       "$err" "timeout 'soon'"
assert_contains "an unknown key is named"      "$err" "unknown key 'colour'"
printf 'name=5\nhost=["a"]\ncwd="/x"\nwhen="d"\nprompt="p"\nenabled="false"\n' > "$jobs/typed.toml"
err="$(. "$APP/bin/lib.sh"; sj_job_get typed 2>&1 >/dev/null)"
assert_contains "a wrong type is named, not a traceback" "$err" "'name' must be a string"
assert_contains "enabled = \"false\" is refused, not read as true" "$err" "'enabled' must be true or false"
check_fails "  …and no traceback" bash -c 'grep -q Traceback <<<"$1"' _ "$err"
rm -f "$jobs/typed.toml"
check_fails "a name that is a path is refused" bash -c '. "$1/bin/lib.sh"; sj_job_get ../etc 2>/dev/null' _ "$APP"
rm -f "$jobs/bad.toml"

section "--dry-run prints the command and runs nothing"
out="$(bash "$J" run daily --dry-run 2>&1)"
assert_contains "claude -p with its own session id" "$out" "claude -p --session-id "
assert_contains "model and effort"         "$out" "--model claude-opus-5-5 --effort medium"
assert_contains "the profile as settings"  "$out" "--settings $jobs/profiles/p.json"
assert_contains "dontAsk, stream-json"     "$out" "--permission-mode dontAsk --output-format stream-json --verbose"
assert_contains "the prompt last"          "$out" "/daily-outreach"
assert_contains "the turn resumes it"      "$out" "then: timeout 120 claude -p --resume "
assert_contains "on_failure: a fresh session" "$out" "# on failure or timeout: timeout 1800 claude -p --session-id \\<new-session-uuid\\>"
assert_contains "  …with {cwd} expanded"   "$out" "/incident-report\\ job-failure\\ $SANDBOX/work"
assert_contains "the job env"              "$out" "SCRUBJAY_JOB=daily"
assert_no_file  "no claude was started"    "$SANDBOX/claude.calls"
assert_no_file  "no pre ran"               "$SANDBOX/work/pre.txt"

section "a run on another host is refused"
check_fails "CLAUDE_HOST=laptop refuses" env CLAUDE_HOST=laptop bash "$J" run daily
assert_no_file "and starts nothing" "$SANDBOX/claude.calls"

section "a run: pre, the prompt, the turn, a record, relayed, notified"
CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=outer bash "$J" run daily >/dev/null 2>&1; rc=$?
assert_eq "exit 0" "0" "$rc"
assert_eq "a multi-line pre is one command" "pre-ran multi" "$(tr '\n' ' ' < "$SANDBOX/work/pre.txt" | sed 's/ $//')"
assert_contains "the agent does not inherit the calling session" "$(head -n 1 "$SANDBOX/claude.env")" "parent="
assert_file "pre ran in the job's folder" "$SANDBOX/work/pre.txt"
assert_eq "two claude calls (prompt + turn)" "2" "$(wc -l < "$SANDBOX/claude.calls" | tr -d ' ')"
sid="$(head -n 1 "$SANDBOX/claude.calls" | sed 's/.*--session-id \([^ ]*\).*/\1/')"
assert_contains "the turn resumed the same session" "$(sed -n 2p "$SANDBOX/claude.calls")" "--resume $sid"
assert_contains "the agent saw the job env" "$(head -n 1 "$SANDBOX/claude.env")" "job=daily"
assert_contains "push is off for it"        "$(head -n 1 "$SANDBOX/claude.env")" "push=off"
rec="$(ls "$HOME/.scrubjay/run/jobs/daily/"*.run 2>/dev/null | tail -n 1)"
check "a record was written" test -f "$rec"
assert_eq "status ok"                 "ok" "$(jq -r .status "$rec")"
assert_eq "trigger manual"            "manual" "$(jq -r .trigger "$rec")"
assert_eq "the session"               "$sid" "$(jq -r '.sessions[0]' "$rec")"
assert_eq "the last reply"            "Made 2 drafts." "$(jq -r .result "$rec")"
assert_eq "usage summed over calls"   "200" "$(jq -r .usage.input_tokens "$rec")"
assert_eq "denied calls are listed"   "git push" "$(jq -r '.denied[0].input.command' "$rec")"
assert_eq "exit codes per call"       "[0,0]" "$(jq -c .exit_codes "$rec")"
rid="$(jq -r .run "$rec")"
assert_file "relayed beside the transcripts" "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/daily/$rid.run"
assert_file "the stream too"                 "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/daily/$rid.stream"
assert_eq "notify got the record on stdin"   "$rid" "$(jq -r .run "$SANDBOX/notified.json" 2>/dev/null)"
assert_no_file "the lock is released"        "$HOME/.scrubjay/run/jobs/daily/.lock"
assert_contains "status shows it" "$(bash "$J" status daily 2>&1)" "ok"

section "the job log: a line per run, each run's output, both beside the records; old runs pruned"
runs="$HOME/.scrubjay/run/jobs"; arch="$SCRUBJAY_LOCAL_CHATS/testhost/jobs"
assert_contains "a line for the run" "$(cat "$runs/jobs.log")" "daily · $rid · ok · "
assert_file "the run's output beside its record" "$runs/daily/$rid.log"
assert_contains "  …which holds what pre printed" "$(cat "$runs/daily/$rid.log")" "# daily · $rid · ok"
assert_file "the log is relayed"           "$arch/jobs.log"
assert_file "the run's output too"         "$arch/daily/$rid.log"
mkdir -p "$runs/daily/20200101-053000-dead"; : > "$runs/daily/20200101-053000-dead.run"; : > "$arch/daily/20200101-053000-dead.stream"
: > "$runs/daily/scratch"   # not a run: left be
printf '2020-01-01 05:42 · daily · 20200101-053000-dead · ok · 1m0s · session deadbeef\n' | cat - "$runs/jobs.log" > "$runs/jobs.log.t" && mv "$runs/jobs.log.t" "$runs/jobs.log"
bash "$J" run daily >/dev/null 2>&1
assert_no_file "an old run's files go"        "$runs/daily/20200101-053000-dead.run"
assert_no_file "  …its work folder"           "$runs/daily/20200101-053000-dead"
assert_no_file "  …and the archive's copy"    "$arch/daily/20200101-053000-dead.stream"
assert_file    "what is no run stays"         "$runs/daily/scratch"
assert_file    "this run stays"               "$runs/daily/$rid.run"
assert_eq "an old line goes, the runs stay" "0 2" "$(grep -c '^2020-' "$runs/jobs.log") $(grep -c ' · daily · ' "$runs/jobs.log")"
SCRUBJAY_JOB_KEEP_DAYS=0 bash -c ': > "$1/daily/20200101-053000-keep.run"; bash "$2" run daily' _ "$runs" "$J" >/dev/null 2>&1
assert_file "SCRUBJAY_JOB_KEEP_DAYS=0 keeps all" "$runs/daily/20200101-053000-keep.run"
rm -f "$runs/daily/20200101-053000-keep.run" "$runs/daily/scratch"

section "the doctor: where the job log is; a failed run counts for a day"
doc() { SCRUBJAY_TRANSCRIPT_BACKEND=local SJ_JOB_UNIT_DIR="$SANDBOX/units" SJ_JOB_SYSTEMCTL=true bash "$APP/bin/sj-doctor.sh" jobs 2>&1 | sed "s/\x1b\[[0-9;]*m//g"; }
mkdir -p "$SANDBOX/units"; : > "$SANDBOX/units/scrubjay-job-daily.timer"
assert_contains "it names the log in the archive" "$(doc)" "job log: $SCRUBJAY_LOCAL_CHATS/testhost/jobs/jobs.log"
last="$(ls "$runs/daily/"*.run | tail -n 1)"
jq '.status = "failed" | .reason = "claude exited 1 (prompt)"' "$last" > "$last.t" && mv "$last.t" "$last"
assert_contains "a failed run today: ✗" "$(doc)" "✗ job daily: last run failed"
touch -d '2 days ago' "$last" 2>/dev/null || touch -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null)" "$last"
out="$(doc)"
assert_contains "two days on: a note, no ✗" "$out" "over a day ago, no longer counted"
case "$out" in *"✗ job daily"*) _no "  …and no ✗" "$out" ;; *) _ok "  …and no ✗" ;; esac

section "an overlapping run is a skipped record, not a second agent"
mkdir -p "$HOME/.scrubjay/run/jobs/daily/.lock"; sleep 300 & holder=$!
echo "$holder" > "$HOME/.scrubjay/run/jobs/daily/.lock/pid"; echo "R1" > "$HOME/.scrubjay/run/jobs/daily/.lock/run"
: > "$SANDBOX/claude.calls"
bash "$J" run daily >/dev/null 2>&1
assert_eq "no claude started" "0" "$(wc -l < "$SANDBOX/claude.calls" | tr -d ' ')"
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"   # notify sees every run
assert_eq "status skipped"  "skipped" "$(jq -r .status "$rec")"
assert_contains "it says why" "$(jq -r .reason "$rec")" "overlap: run R1"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
check "a dead holder's lock is taken over" bash "$J" run daily
rm -rf "$HOME/.scrubjay/run/jobs/daily/.lock"

section "failures say what failed"
sed -i.bak 's/^timeout.*/timeout = "1s"/' "$jobs/daily.toml" && rm -f "$jobs/daily.toml.bak"
if command -v timeout >/dev/null || command -v gtimeout >/dev/null; then
  STUB_JOB=slow bash "$J" run daily >/dev/null 2>&1; rc=$?
  rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"   # notify sees every run
  assert_eq "a timeout is status timeout" "timeout" "$(jq -r .status "$rec")"
  assert_eq "and exit 124" "124" "$rc"
  assert_no_file "the lock is released after a timeout" "$HOME/.scrubjay/run/jobs/daily/.lock"
else
  skip "timeout" "no timeout(1) here"
fi
sed -i.bak 's/^timeout.*/timeout = "2min"/' "$jobs/daily.toml" && rm -f "$jobs/daily.toml.bak"
STUB_JOB=fail bash "$J" run daily >/dev/null 2>&1
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"   # notify sees every run
assert_eq "a crash is failed"     "failed" "$(jq -r .status "$rec")"
assert_contains "with its stderr" "$(jq -r .stderr "$rec")" "boom"
STUB_JOB=error bash "$J" run daily >/dev/null 2>&1
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"   # notify sees every run
assert_eq "an error result is failed, whatever the exit code" "failed" "$(jq -r .status "$rec")"
assert_eq "a failure is notified too" "failed" "$(jq -r .status "$SANDBOX/notified.json")"

section "on_failure: a fresh session after a failed run, its outcome in the record"
: > "$SANDBOX/claude.calls"; : > "$SANDBOX/claude.env"
STUB_JOB=fail bash "$J" run daily >/dev/null 2>&1
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"
assert_eq "two claude calls (the failed prompt + on_failure)" "2" "$(wc -l < "$SANDBOX/claude.calls" | tr -d ' ')"
fsid="$(sed -n 2p "$SANDBOX/claude.calls" | sed 's/.*--session-id \([^ ]*\).*/\1/')"
assert_contains "it is a new session, not a resume" "$(sed -n 2p "$SANDBOX/claude.calls")" "--session-id $fsid"
check "  …with another id" test "$fsid" != "$(jq -r .session "$rec")"
assert_contains "its prompt"                 "$(sed -n 2p "$SANDBOX/claude.calls")" "/incident-report job-failure $SANDBOX/work"
assert_contains "it is told the record"      "$(sed -n 2p "$SANDBOX/claude.env")" "failed=$rec"
assert_contains "  …and the failed stream"   "$(sed -n 2p "$SANDBOX/claude.env")" "fstream=${rec%.run}.stream"
assert_eq "the run stays failed"             "failed" "$(jq -r .status "$rec")"
assert_eq "the record carries its session"   "$fsid" "$(jq -r .on_failure.session "$rec")"
assert_eq "  …its status"                    "ok" "$(jq -r .on_failure.status "$rec")"
assert_eq "  …and its last reply"            "Made 2 drafts." "$(jq -r .on_failure.result "$rec")"
assert_eq "notify sees it"                   "$fsid" "$(jq -r .on_failure.session "$SANDBOX/notified.json")"
assert_file "relayed with the record"        "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/daily/$(jq -r .run "$rec").on_failure.stream"
STUB_JOB=fail STUB_ONFAIL=fail bash "$J" run daily >/dev/null 2>&1
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"
assert_eq "an on_failure that fails is recorded as such" "failed" "$(jq -r .on_failure.status "$rec")"
assert_no_file "the lock is released after it" "$HOME/.scrubjay/run/jobs/daily/.lock"
: > "$SANDBOX/claude.calls"
bash "$J" run daily >/dev/null 2>&1
rec="$HOME/.scrubjay/run/jobs/daily/$(jq -r .run "$SANDBOX/notified.json").run"
assert_eq "an ok run starts no on_failure" "2" "$(wc -l < "$SANDBOX/claude.calls" | tr -d ' ')"
assert_eq "  …and has no on_failure field" "null" "$(jq -r .on_failure "$rec")"

section "a spec without notify: a push for failures and results with a URL, through sj-notify"
# No real request: curl is a stub that keeps each body. The topic is a secret and must not leak.
export SJ_NOTIFY_CURL="$SANDBOX/stubbin/curl" SCRUBJAY_NTFY_URL=https://ntfy.example SCRUBJAY_NTFY_TOPIC=sekrit-topic-77
mkdir -p "$SANDBOX/pushes"
cat > "$SANDBOX/stubbin/curl" <<'EOF'
#!/usr/bin/env bash
n=$(( $(ls "$SANDBOX/pushes" | grep -c '^body\.') + 1 ))
printf '%s\n' "curl $*" > "$SANDBOX/pushes/args.$n"
while [ $# -gt 0 ]; do case "$1" in --data-binary) cat "${2#@}" > "$SANDBOX/pushes/body.$n"; shift ;; esac; shift; done
echo '{"id":"x"}'
EOF
chmod +x "$SANDBOX/stubbin/curl"
pushes() { find "$SANDBOX/pushes" -name 'body.*' | wc -l | tr -d ' '; }
lastpush() { cat "$SANDBOX/pushes/body.$(pushes)"; }
sed '/^notify/d; /^on_failure/d; s/^name.*/name = "plain"/' "$jobs/daily.toml" > "$jobs/plain.toml"
assert_contains "a dry run names the default" "$(bash "$J" run plain --dry-run 2>&1)" "sj-notify.sh job < record"

bash "$J" run plain >/dev/null 2>&1
assert_eq "an ok run with no URL pushes nothing" "0" "$(pushes)"
STUB_JOB=fail bash "$J" run plain >/dev/null 2>&1
assert_eq "a failed run pushes once" "1" "$(pushes)"
# The failed run's id by its status: two runs in one second sort by their random suffix, not by time
b="$(lastpush)"; rid="$(jq -r 'select(.status == "failed") | .run' "$HOME/.scrubjay/run/jobs/plain/"*.run)"
assert_eq "  …titled by job, outcome and host" "job plain failed on testhost" "$(jq -r .title <<<"$b")"
assert_contains "  …with the reason"           "$(jq -r .message <<<"$b")" "claude exited 3 (prompt)"
assert_contains "  …and where the record is"   "$(jq -r .message <<<"$b")" "sj job log plain $rid"
assert_eq "  …at high priority, a dodo"        "4 dodo" "$(jq -r '"\(.priority) \(.tags[0])"' <<<"$b")"
assert_eq "  …to the configured topic"         "sekrit-topic-77" "$(jq -r .topic <<<"$b")"
check "the topic is on no command line" bash -c "! grep -rq sekrit-topic-77 '$SANDBOX/pushes'/args.*"
check "  …and in no log" bash -c "! grep -rq sekrit-topic-77 '$HOME/.scrubjay/run/jobs/plain/'"

STUB_RESULT='Opened https://github.com/o/r/pull/12. See https://ci.example/run/1 too' bash "$J" run plain >/dev/null 2>&1
b="$(lastpush)"
assert_eq "an ok run whose reply has a PR pushes" "2" "$(pushes)"
assert_eq "  …titled done"                    "job plain done on testhost" "$(jq -r .title <<<"$b")"
assert_contains "  …with the PR, not the first URL" "$(jq -r .message <<<"$b")" "https://github.com/o/r/pull/12"
assert_eq "  …a tap opens it"                 "https://github.com/o/r/pull/12" "$(jq -r .click <<<"$b")"
STUB_RESULT='Report at https://example.org/r/9.' bash "$J" run plain >/dev/null 2>&1
assert_eq "any URL is worth a push, without its full stop" "https://example.org/r/9" "$(lastpush | jq -r .click)"

mkdir -p "$HOME/.scrubjay/run/jobs/plain/.lock"; sleep 300 & holder=$!
echo "$holder" > "$HOME/.scrubjay/run/jobs/plain/.lock/pid"
n="$(pushes)"; bash "$J" run plain >/dev/null 2>&1
assert_eq "a skipped run pushes nothing" "$n" "$(pushes)"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; rm -rf "$HOME/.scrubjay/run/jobs/plain/.lock"

top() { sed -i.bak "1a\\
$1" "$jobs/plain.toml" && rm -f "$jobs/plain.toml.bak"; }   # top-level: [[turns]] ends the file
top 'on_failure = "/incident-report x"'
STUB_JOB=fail STUB_RESULT='Root cause: the API token expired.' bash "$J" run plain >/dev/null 2>&1
assert_contains "the on_failure session's finding is in it" "$(lastpush | jq -r .message)" "on_failure (ok): Root cause: the API token expired."
SCRUBJAY_QUIET_HOURS=22:00-07:00 SJ_NOTIFY_NOW=03:00 STUB_JOB=fail bash "$J" run plain >/dev/null 2>&1
assert_eq "in quiet hours it still goes out, silent" "2" "$(lastpush | jq -r .priority)"

n="$(pushes)"; top 'notify = "off"'
STUB_JOB=fail bash "$J" run plain >/dev/null 2>&1
assert_eq 'notify = "off" pushes nothing' "$n" "$(pushes)"
sed -i.bak '/^notify/d' "$jobs/plain.toml" && rm -f "$jobs/plain.toml.bak"
printf 'cat > %q; echo "push=${SCRUBJAY_PUSH:-unset}" >> %q\n' "$SANDBOX/default-notified.json" "$SANDBOX/default-notified.json.env" > "$jobs/notify.sh"
STUB_JOB=fail bash "$J" run plain >/dev/null 2>&1
assert_eq "<data>/jobs/notify.sh replaces the built-in" "$n" "$(pushes)"
assert_eq "  …and gets the record" "failed" "$(jq -r .status "$SANDBOX/default-notified.json")"
assert_eq "  …without the agent's push-off" "push=unset" "$(cat "$SANDBOX/default-notified.json.env")"
rm -rf "$jobs/notify.sh" "$jobs/plain.toml" "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/plain" "$HOME/.scrubjay/run/jobs/plain"
unset SJ_NOTIFY_CURL SCRUBJAY_NTFY_URL SCRUBJAY_NTFY_TOPIC

section "install writes user units for this host's enabled jobs"
cp "$jobs/daily.toml" "$jobs/elsewhere.toml"; sed -i.bak 's/^name.*/name = "elsewhere"/; s/^host.*/host = "laptop"/' "$jobs/elsewhere.toml"; rm -f "$jobs/elsewhere.toml.bak"
units="$SANDBOX/units"; mkdir -p "$units"
printf '[Timer]\n' > "$units/scrubjay-job-gone.timer"
out="$(SJ_JOB_UNIT_DIR="$units" SJ_JOB_SYSTEMCTL=echo bash "$J" install 2>&1)"
assert_file "the service"  "$units/scrubjay-job-daily.service"
assert_contains "it runs the job on schedule" "$(cat "$units/scrubjay-job-daily.service")" 'sj-job.sh" run daily --trigger schedule'
assert_contains "no start timeout of its own" "$(cat "$units/scrubjay-job-daily.service")" "TimeoutStartSec=infinity"
assert_contains "the script path is quoted" "$(cat "$units/scrubjay-job-daily.service")" "ExecStart=\"$APP/bin/sj-job.sh\""
assert_contains "the timer has the spec's when" "$(cat "$units/scrubjay-job-daily.timer")" "OnCalendar=Mon..Fri *-*-* 05:30:00"
assert_no_file "no unit for another host's job" "$units/scrubjay-job-elsewhere.timer"
SJ_JOB_UNIT_DIR="$units" SJ_JOB_SYSTEMCTL=echo SJ_JOB_CLAUDE="$SANDBOX/stubbin/claude" PATH=/usr/bin:/bin bash "$J" install >/dev/null 2>&1
assert_contains "a minimal PATH still gets claude's folder" "$(cat "$units/scrubjay-job-daily.service")" "PATH=$SANDBOX/stubbin:$HOME/.local/bin:/usr/bin:/bin\""
assert_no_file "a unit for a gone job is pruned" "$units/scrubjay-job-gone.timer"
assert_contains "the timer is enabled" "$out" "--user enable --now scrubjay-job-daily.timer"
assert_contains "list says where each runs" "$(SJ_JOB_UNIT_DIR="$units" bash "$J" list)" "elsewhere"

section "/sjjob: nothing is status, a run goes to the background"
assert_contains "no arguments: status" "$(bash "$J" slash 2>&1)" "JOB"
assert_contains "log passes through" "$(bash "$J" slash log daily 2>&1)" '"job": "daily"'
: > "$SANDBOX/claude.calls"; : > "$SANDBOX/notified.json"
out="$(bash "$J" slash run daily 2>&1)"
assert_contains "run says it started in the background" "$out" "started daily in the background"
for _ in $(seq 50); do [ -s "$SANDBOX/notified.json" ] && break; sleep 0.2; done
assert_eq "  …and the run happened" "ok" "$(jq -r .status "$SANDBOX/notified.json" 2>/dev/null)"
assert_contains "a dry run stays in the foreground" "$(bash "$J" slash run daily --dry-run 2>&1)" "claude -p --session-id"

section "arguments: {{args}} in the prompts, never in the shell parts"
cat > "$jobs/argjob.toml" <<EOF
name    = "argjob"
host    = "testhost"
cwd     = "$SANDBOX/work"
timeout = "2min"
args    = "<pr>"
prompt  = "/check {{args}}"
pre     = ["echo {{args}} > {cwd}/args.txt"]
[[turns]]
prompt  = "Again for {{args}}."
EOF
spec="$(. "$APP/bin/lib.sh"; sj_job_get argjob "#7 now")"
assert_eq "the job's prompt"        "/check #7 now" "$(jq -r .prompt <<<"$spec")"
assert_eq "a turn's prompt"         "Again for #7 now." "$(jq -r '.turns[0]' <<<"$spec")"
assert_eq "pre keeps it literal"    "echo {{args}} > $SANDBOX/work/args.txt" "$(jq -r '.pre[0]' <<<"$spec")"
assert_eq "the hint is in the spec" "<pr>" "$(jq -r .args <<<"$spec")"
assert_eq "no arguments: empty"     "/check " "$(. "$APP/bin/lib.sh"; sj_job_get argjob | jq -r .prompt)"
assert_contains "run -- <args> fills them" "$(bash "$J" run argjob --dry-run -- 42 more 2>&1)" '/check\ 42\ more'
assert_contains "a # and a ' survive as arguments" "$(bash "$J" run argjob --dry-run -- "fix #7, don't merge" 2>&1)" "$(printf '%q' "/check fix #7, don't merge")"
assert_contains "--args too" "$(bash "$J" run argjob --dry-run --args "a > b" 2>&1)" "$(printf '%q' "/check a > b")"
assert_contains "--dry-run inside the arguments is an argument" "$(bash "$J" slash run argjob --dry-run -- explain --dry-run 2>&1)" '/check\ explain\ --dry-run'
assert_contains "/sjjob run passes them, behind --detach" "$(bash "$J" slash run argjob --dry-run -- 42 2>&1)" '/check\ 42'

section "skills: a /flow-<name> for each workflow here, only you start it"
cat > "$jobs/wf.toml" <<EOF
name = "wf"
host = "testhost"
cwd  = "$SANDBOX/work"
description = "review a PR: read-only"
args = "<pr number>"
[[steps]]
role = "task"
prompt = "Review #{{args}}."
EOF
sed -e 's/^name = "wf"/name = "wf-away"/' -e 's/^host = "testhost"/host = "laptop"/' "$jobs/wf.toml" > "$jobs/wf-away.toml"
F="$SANDBOX/flows"; mkdir -p "$F/flow-gone"; echo old > "$F/flow-gone/SKILL.md"
bash "$J" skills "$F"
check "a workflow gets one"              test -f "$F/flow-wf/SKILL.md"
assert_no_file "a plain job does not"    "$F/flow-daily/SKILL.md"
assert_no_file "another host's does not" "$F/flow-wf-away/SKILL.md"
assert_no_file "a gone workflow's goes"  "$F/flow-gone/SKILL.md"
sk="$(cat "$F/flow-wf/SKILL.md" 2>/dev/null)"
assert_contains "named"                  "$sk" "name: flow-wf"
assert_contains "the description, for the / menu" "$sk" 'description: "workflow: review a PR: read-only"'
assert_contains "the args as its hint"   "$sk" 'argument-hint: "<pr number>"'
assert_contains "never started by the model" "$sk" "disable-model-invocation: true"
assert_contains "it starts the run, detached" "$sk" "sj-job.sh run --detach wf"
assert_contains "  …and may run only that" "$sk" "allowed-tools: Bash(bash "
check "  …the arguments are never pasted into a shell line" bash -c '! grep -q "^!\`" <<<"$1"' _ "$sk"
assert_contains "  …the model quotes them as one word" "$sk" "one single-quoted shell word"
out="$(bash "$J" flows)"
assert_contains "flows: where specs go"  "$out" "jobs: $jobs"
assert_contains "  …the templates"       "$out" "skeleton/data/jobs/profiles"
assert_contains "  …this host's workflow, its args and description" "$out" "/flow-wf <pr number>"
check "  …not another host's" bash -c '! grep -q flow-wf-away <<<"$1"' _ "$out"
for t in read-only repo-pr web-research; do
  check "template $t parses" jq -e .permissions.allow "$APP/skeleton/data/jobs/profiles/$t.json"
done
rm -f "$jobs/argjob.toml" "$jobs/wf.toml" "$jobs/wf-away.toml"

section "cost: a session's running total, not the sum of its results"
# 2026-12-09: one process, five results (one per wake after a background subagent), each repeating
# the session's total, recorded as five times the cost. A --resume carries the total on too.
r='{"type":"result","subtype":"success","session_id":"%s","total_cost_usd":%s,"usage":{"output_tokens":10}}\n'
{ printf "$r" s1 1.0; printf "$r" s1 1.0; printf "$r" s1 1.5; printf "$r" s2 0.25; } > "$SANDBOX/cost.stream"
echo '{}' > "$SANDBOX/cost.meta"
cr="$(python3 "$APP/bin/sj-job.py" record "$SANDBOX/cost.meta" "$SANDBOX/cost.stream")"
assert_eq "last total per session, summed" "1.75" "$(jq -r .cost_usd <<<"$cr")"
assert_eq "usage still sums"               "40"   "$(jq -r .usage.output_tokens <<<"$cr")"

section "the catalogue row of a job run"
. "$APP/bin/lib.sh"
log="$SANDBOX/log"; : > "$log"
printf '{"type":"user","message":{"role":"user","content":"/daily-outreach"},"cwd":"/w","sessionId":"s1"}\n' > "$SANDBOX/t.jsonl"
SCRUBJAY_JOB=daily SCRUBJAY_RUN=20261130-053000-ab12 SCRUBJAY_TRIGGER=schedule SCRUBJAY_JOB_SESSION=s1 \
  sj_log_row "$log" s1 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:30" ""
# Its SessionStart reconciles other sessions with the same env: those are not the run.
SCRUBJAY_JOB=daily SCRUBJAY_RUN=20261130-053000-ab12 SCRUBJAY_TRIGGER=schedule SCRUBJAY_JOB_SESSION=s1 \
  sj_log_row "$log" s2 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:30" ""
assert_eq "another session written in a run's env is not tagged" "0" "$(grep 'session=s2' "$log" | grep -c 'job=')"
row="$(grep 'session=s1' "$log")"
assert_contains "job fields"          "$row" " | job=daily | run=20261130-053000-ab12 | trigger=schedule"
assert_contains "titled by job + day" "$row" '"daily · 2026-11-30"'
sj_log_row "$log" s1 /w "$SANDBOX/t.jsonl" claude testhost "" "" refresh
assert_contains "a refresh without the env keeps them" "$(grep "session=s1" "$log" | tail -n 1)" " | job=daily | run=20261130-053000-ab12"

section "the catalogue row of a task agent (sj ctl run)"
tlog="$SANDBOX/tlog"; : > "$tlog"
SCRUBJAY_TASK_SESSION=s1 SCRUBJAY_TASK_PARENT=pppp1111 sj_log_row "$tlog" s1 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:30" ""
SCRUBJAY_TASK_SESSION=s1 SCRUBJAY_TASK_PARENT=pppp1111 sj_log_row "$tlog" s2 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:30" ""
assert_contains "the task's row names its starter" "$(grep 'session=s1' "$tlog")" " | task=pppp1111"
assert_eq "another session in its env is no task" "0" "$(grep 'session=s2' "$tlog" | grep -c 'task=')"
sj_log_row "$tlog" s1 /w "$SANDBOX/t.jsonl" claude testhost "" "" refresh
assert_contains "a refresh keeps it" "$(grep 'session=s1' "$tlog" | tail -n 1)" " | task=pppp1111"
: > "$tlog"; SCRUBJAY_TASK_SESSION=s1 sj_log_row "$tlog" s1 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:30" ""
assert_contains "started by a person: task=person" "$(grep 'session=s1' "$tlog")" " | task=person"

# the viewer: a task agent's node names its starter, and an edge runs from the starter to it
: > "$tlog"
sj_log_row "$tlog" aaaa0000-1111-4222-8333-444444444444 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:00" ""
SCRUBJAY_TASK_SESSION=bbbb0000-1111-4222-8333-444444444444 SCRUBJAY_TASK_PARENT=aaaa0000-1111-4222-8333-444444444444 \
  sj_log_row "$tlog" bbbb0000-1111-4222-8333-444444444444 /w "$SANDBOX/t.jsonl" claude testhost "2026-11-30 05:10" ""
mkdir -p "$SCRUBJAY_DATA/logs"; cp "$tlog" "$SCRUBJAY_DATA/logs/taskhost.log"
out="$(python3 - "$APP" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1] + "/view")
import sj_view as v
st = v.State("t", 0, 60, v.sj.roots())
g = v.graph(st)
n = {x["sid"]: x for x in g["nodes"]}
print(json.dumps({"task": n["bbbb0000-1111-4222-8333-444444444444"]["task"],
                  "edges": [e for e in g["edges"] if e["kind"] == "spawn"]}))
PY
)"
assert_eq "the viewer: the node names its starter" "aaaa0000-1111-4222-8333-444444444444" "$(jq -r .task <<<"$out")"
assert_eq "  …and the starter has an edge to it" "aaaa0000>bbbb0000:task" "$(jq -r '.edges[] | "\(.from[:8])>\(.to[:8]):\(.label)"' <<<"$out")"
rm -f "$SCRUBJAY_DATA/logs/taskhost.log"

section "the viewer: /api/jobs reads the records, a node carries its job"
cp "$log" "$SCRUBJAY_DATA/logs/testhost.log"
out="$(python3 - "$APP" <<'PY'
import json, sys, types
from pathlib import Path
sys.path.insert(0, sys.argv[1] + "/view")
import sj_view as v
r = v.sj.roots()
st = types.SimpleNamespace(r=r, run_dir=Path.home() / ".scrubjay" / "run")
j = {x["name"]: x for x in v.jobs(st)["jobs"]}
rows = v._rows(r)
n = v._node("s1", rows["s1"], v.Archive(r))
starts = [x["start"] for x in j["daily"]["runs"]]
print(json.dumps({"names": sorted(j), "runs": len(j["daily"]["runs"]), "sorted": starts == sorted(starts, reverse=True),
                  "when": j["daily"]["spec"]["when"], "job": n["job"], "run": n["run"], "trigger": n["trigger"]}))
PY
)"
assert_eq "both jobs, the remote one too" '["daily","elsewhere"]' "$(jq -c .names <<<"$out")"
check "every run here, once (archive + local copy folded)" test "$(jq .runs <<<"$out")" -eq "$(ls "$HOME/.scrubjay/run/jobs/daily/"*.run | wc -l)"
assert_eq "newest first"         "true" "$(jq -r .sorted <<<"$out")"
assert_eq "the spec's when"      "Mon..Fri *-*-* 05:30:00" "$(jq -r .when <<<"$out")"
assert_eq "the node's job"       "daily schedule" "$(jq -r '"\(.job) \(.trigger)"' <<<"$out")"

finish
