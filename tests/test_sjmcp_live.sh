#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# sjmcp's sj_live and sj_jobs (core_live, core_jobs): what a supervising agent can check from a prompt,
# without a shell. What must hold: this machine's leases are read here and checked against their
# process, another host's are relayed snapshots, old ones and long-ended ones drop out, a waiting
# agent sorts first; a job's runs come newest first from the archive and this machine, one run read
# twice is one, and an unknown job is an error, not an empty success. Through the core_* functions,
# like tests/test_sjmcp.sh: no MCP handshake, stdlib only.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
if ! need_cmd python3 "sjmcp live/jobs"; then finish; exit; fi
export SCRUBJAY_RUN_DIR="$SANDBOX/run"
NOW="$(date +%s)"
lease() {  # lease <dir> <sid> <state> <seconds ago> [pid]
  mkdir -p "$1"
  jq -nc --arg s "$2" --arg st "$3" --argjson ts $((NOW - $4)) --arg pid "${5:-}" \
    '{sid: $s, state: $st, ts: $ts, cwd: "/w"} + (if $pid == "" then {} else {pid: ($pid | tonumber)} end)' > "$1/$2.lease"
}
sleep 60 & alive=$!
trap 'kill $alive 2>/dev/null' EXIT
lease "$SCRUBJAY_RUN_DIR/live" aaaa1111-0000-4000-8000-000000000001 idle 30 "$alive"
lease "$SCRUBJAY_RUN_DIR/live" bbbb2222-0000-4000-8000-000000000002 working 30 999999
lease "$SCRUBJAY_LOCAL_CHATS/laptop/live" cccc3333-0000-4000-8000-000000000003 waiting 120
lease "$SCRUBJAY_LOCAL_CHATS/laptop/live" dddd4444-0000-4000-8000-000000000004 idle $((8 * 86400))
lease "$SCRUBJAY_LOCAL_CHATS/laptop/live" eeee5555-0000-4000-8000-000000000005 ended $((2 * 86400))
lease "$SCRUBJAY_LOCAL_CHATS/testhost/live" ffff6666-0000-4000-8000-000000000006 idle 10   # our own relayed copy
mkdir -p "$SCRUBJAY_DATA/logs"
printf '2026-12-01 10:00 | laptop | /w | "fix the retry loop" | session=cccc3333-0000-4000-8000-000000000003 | harness=claude\n' > "$SCRUBJAY_DATA/logs/laptop.log"

mkdir -p "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/nightly" "$SCRUBJAY_RUN_DIR/jobs/nightly" "$SCRUBJAY_DATA/jobs"
run() {  # run <dir> <run-id> <status> <start>
  jq -nc --arg r "$2" --arg s "$3" --arg t "$4" \
    '{job: "nightly", run: $r, status: $s, start: $t, host: "testhost", reason: (if $s == "ok" then "" else "claude exited 1 (prompt)" end),
      result: "Opened https://example.org/pr/1", sessions: ["s1"], cost_usd: 0.5, billing: "subscription", denied: [{tool: "Bash"}],
      on_failure: (if $s == "ok" then null else {status: "ok", result: "Root cause: a token expired."} end),
      steps: [{id: "review", status: "ok"}, {id: "fix", status: "not_run", reason: "nothing it depends on failed"}]}' > "$1/$2.run"
}
run "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/nightly" 20261201-0300-aaaa ok 2026-12-01T03:00:00Z
run "$SCRUBJAY_LOCAL_CHATS/testhost/jobs/nightly" 20261202-0300-bbbb failed 2026-12-02T03:00:00Z
run "$SCRUBJAY_RUN_DIR/jobs/nightly" 20261202-0300-bbbb failed 2026-12-02T03:00:00Z      # relayed and local: one
run "$SCRUBJAY_RUN_DIR/jobs/nightly" 20261203-0300-cccc ok 2026-12-03T03:00:00Z          # not relayed yet
printf 'name = "nightly"\nhost = "testhost"\ncwd = "/w"\nwhen = "*-*-* 03:00:00"\nprompt = "/x"\n' > "$SCRUBJAY_DATA/jobs/nightly.toml"

out="$(SCRUBJAY_HOST=testhost python3 - "$APP" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1] + "/mcp")
import sjmcp_server as s
live = s.core_live()
rows = {r["sid8"]: r for r in live["sessions"]}
jobs = s.core_jobs()
one = s.core_jobs(job="nightly", runs=1)
print(json.dumps({"order": [r["sid8"] for r in live["sessions"]], "rows": rows, "laptop": [r["sid8"] for r in s.core_live(None, "laptop")["sessions"]],
                  "jobs": jobs, "one": one, "none": s.core_jobs(job="nope")}))
PY
)"
section "sj_live"
assert_eq "waiting first, then working, idle, exited" '["cccc3333","aaaa1111","bbbb2222"]' "$(jq -c .order <<<"$out")"
assert_eq "here: a lease whose process lives keeps its state" "idle here" "$(jq -r '.rows.aaaa1111 | "\(.state) \(.source)"' <<<"$out")"
assert_eq "here: one whose process is gone exited" "exited" "$(jq -r .rows.bbbb2222.state <<<"$out")"
assert_eq "another host's: a relayed snapshot" "waiting relayed laptop" "$(jq -r '.rows.cccc3333 | "\(.state) \(.source) \(.host)"' <<<"$out")"
assert_eq "  …with its topic from the catalogue" "fix the retry loop" "$(jq -r .rows.cccc3333.topic <<<"$out")"
assert_eq "a lease past 7 days and one ended 2 days ago drop out" "null null" "$(jq -r '"\(.rows.dddd4444) \(.rows.eeee5555)"' <<<"$out")"
assert_eq "this host's relayed copy gives way to its own run dir" "null" "$(jq -r .rows.ffff6666 <<<"$out")"
assert_eq "host= filters" '["cccc3333"]' "$(jq -c .laptop <<<"$out")"

section "sj_jobs"
assert_eq "the job, its host and schedule" "nightly testhost *-*-* 03:00:00" "$(jq -r '.jobs.jobs[0] | "\(.name) \(.host) \(.when)"' <<<"$out")"
assert_eq "runs newest first, relayed and local folded" '["20261203-0300-cccc","20261202-0300-bbbb","20261201-0300-aaaa"]' "$(jq -c '[.jobs.jobs[0].runs[].run]' <<<"$out")"
assert_eq "a failed run: its reason" "claude exited 1 (prompt)" "$(jq -r '.jobs.jobs[0].runs[1].reason' <<<"$out")"
assert_eq "  …what on_failure found" "Root cause: a token expired." "$(jq -r '.jobs.jobs[0].runs[1].on_failure.result' <<<"$out")"
assert_eq "  …and denied calls, counted" "1" "$(jq -r '.jobs.jobs[0].runs[1].denied' <<<"$out")"
assert_eq "an ok run has no on_failure field" "null" "$(jq -r '.jobs.jobs[0].runs[0].on_failure' <<<"$out")"
assert_eq "each step's outcome" "review=ok fix=not_run" "$(jq -r '[.jobs.jobs[0].runs[0].steps[] | "\(.id)=\(.status)"] | join(" ")' <<<"$out")"
assert_eq "billing beside the cost" "0.5 subscription" "$(jq -r '.jobs.jobs[0].runs[0] | "\(.cost_usd) \(.billing)"' <<<"$out")"
assert_eq "runs= caps them" "1" "$(jq -r '.one.jobs[0].runs | length' <<<"$out")"
assert_contains "an unknown job is an error" "$(jq -r .none.error <<<"$out")" "no job 'nope'"

finish
