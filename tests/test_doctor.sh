#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# bin/sj-doctor.sh — the health seam. Its whole job is to turn a silently degraded machine into a
# loudly degraded one, so the tests that matter are the ones proving it FAILS when it should.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox

git config --global user.email "test@scrubjay.invalid"
git config --global user.name  "scrubjay tests"

doctor() { bash "$APP/bin/sj-doctor.sh" 2>&1; }

section "a sound machine passes and exits 0"
check "exits 0 when the local archive is present and writable" bash "$APP/bin/sj-doctor.sh" --quiet
assert_contains "reports healthy" "$(doctor)" "healthy"

section "a broken relay is reported, not swallowed"
mv "$SCRUBJAY_LOCAL_CHATS" "$SANDBOX/archive-unmounted"     # NAS not mounted
out="$(doctor)"; rc=0; bash "$APP/bin/sj-doctor.sh" --quiet >/dev/null 2>&1 || rc=$?
assert_contains "names the missing archive path" "$out" "archive path missing"
assert_eq "and exits non-zero" "1" "$rc"
mv "$SANDBOX/archive-unmounted" "$SCRUBJAY_LOCAL_CHATS"

section "an unknown backend is refused rather than assumed"
out="$(SCRUBJAY_TRANSCRIPT_BACKEND=nonsense doctor)"
assert_contains "flags the bad value" "$out" "unknown transcript backend"

# ── the memory failures that went unnoticed for weeks ──────────────────────────────────────────
BARE="$SANDBOX/mem.git"; MEM="$SANDBOX/memory"
git init -q --bare -b main "$BARE"
git clone -q "$BARE" "$MEM" 2>/dev/null
git -C "$MEM" symbolic-ref HEAD refs/heads/main
echo hello > "$MEM/note.md"; git -C "$MEM" add -A; git -C "$MEM" commit -q -m first
git -C "$MEM" push -q origin main

section "a healthy memory setup passes"
out="$(SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$BARE" doctor)"
assert_contains "confirms the branch" "$out" "on branch main"
assert_contains "confirms nothing is unpublished" "$out" "no unpublished memory commits"

section "a clone on the wrong branch is caught"
git -C "$MEM" branch -m main master 2>/dev/null
out="$(SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$BARE" doctor)"
assert_contains "names the branch mismatch" "$out" "but the archive uses main"
git -C "$MEM" branch -m master main 2>/dev/null

section "a clone pointing at a stale remote is caught"
out="$(SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$SANDBOX/moved.git" doctor)"
assert_contains "reports the origin mismatch" "$out" "!= configured"

section "commits that never reached the archive are caught"
echo more > "$MEM/note2.md"; git -C "$MEM" add -A; git -C "$MEM" commit -q -m unpublished
out="$(SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$BARE" doctor)"
assert_contains "counts the unpublished commits" "$out" "never published"

section "memory sync being off is informational, not a failure"
out="$(SCRUBJAY_MEMORY_REMOTE="" doctor)"
assert_contains "says it is off" "$out" "memory sync is off"
check "and does not fail the run" bash -c 'SCRUBJAY_MEMORY_REMOTE="" bash "$1/bin/sj-doctor.sh" --quiet' _ "$APP"

section "sections can be selected, like tests/run.sh"
out="$(bash "$APP/bin/sj-doctor.sh" --list 2>&1)"
assert_contains "--list names the sections" "$out" "memory"
out="$(SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$BARE" bash "$APP/bin/sj-doctor.sh" memory 2>&1)"
assert_contains "a narrowed run checks what was asked" "$out" "cross-machine memory"
case "$out" in *"transcript relay"*) _no "and nothing else" "the relay section ran too" ;; *) _ok "and nothing else" ;; esac
assert_contains "the verdict states the narrowed scope" "$out" "(checked: memory)"
# Each section must stand alone: `relay` alone used to abort on an unbound \$backend under set -u.
check "a section that reads shared state still runs alone" bash "$APP/bin/sj-doctor.sh" --quiet relay
check "several sections can be combined" bash "$APP/bin/sj-doctor.sh" --quiet relay harnesses

section "a mistyped section fails loudly instead of passing vacuously"
out="$(bash "$APP/bin/sj-doctor.sh" memroy 2>&1)"; rc=0
bash "$APP/bin/sj-doctor.sh" memroy >/dev/null 2>&1 || rc=$?
assert_eq "exits 2 (usage), not 0" "2" "$rc"
assert_contains "and says what is available" "$out" "no such section"
case "$out" in *healthy*) _no "never reports healthy for checks it did not run" "a typo produced a clean bill of health" ;; *) _ok "never reports healthy for checks it did not run" ;; esac

section "the hc keeper: hc there, the tested version, a core no agent left its session in"
mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/fakehc" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) echo "hc ${FAKE_HC_VERSION:-0.1.23}" ;;
  server) [ -n "${FAKE_HC_PID:-}" ] && echo "{\"pid\": $FAKE_HC_PID}" ;;
esac
EOF
chmod +x "$SANDBOX/stubbin/fakehc"
hcdoc() { SCRUBJAY_KEEPER=hc SCRUBJAY_KEEP=ssh SJ_HC_BIN="$SANDBOX/stubbin/fakehc" bash "$APP/bin/sj-doctor.sh" harnesses 2>&1; }
out="$(hcdoc)"
assert_contains "it says agents run in hc" "$out" "agents run in herdr-core terminals (hc 0.1.23)"
assert_contains "no core: a note, not a failure" "$out" "no core runs now"
assert_contains "the default detach key is named" "$out" 'detach with ctrl+\'
assert_contains "another version is noted" "$(FAKE_HC_VERSION=0.2.0 hcdoc)" "hc: 0.2.0, but scrubjay is tested with 0.1.23"
if [ -r "/proc/$$/environ" ]; then
  env -i PATH="$PATH" CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=x sleep 30 & dirty=$!
  env -i PATH="$PATH" sleep 30 & clean=$!
  sleep 0.2
  assert_contains "a core started from an agent fails" "$(FAKE_HC_PID=$dirty hcdoc)" "was started from inside an agent (CLAUDECODE CLAUDE_CODE_SESSION_ID)"
  assert_contains "  …with the way out" "$(FAKE_HC_PID=$dirty hcdoc)" "hc server restart --fresh"
  assert_contains "a clean core passes" "$(FAKE_HC_PID=$clean hcdoc)" "carries no agent's session"
  kill "$dirty" "$clean" 2>/dev/null; wait "$dirty" "$clean" 2>/dev/null
else
  skip "core environment" "no /proc here"
fi
hcfg="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-core"
mkdir -p "$hcfg"; printf 'detach_key = "ctrl+q"\n' > "$hcfg/config.toml"
assert_contains "a detach key set is shown" "$(hcdoc)" "hc: detach with ctrl+q"
assert_contains "no hc at all fails" "$(SJ_HC_BIN=sj-no-such-hc SCRUBJAY_KEEPER=hc SCRUBJAY_KEEP=ssh bash "$APP/bin/sj-doctor.sh" harnesses 2>&1)" \
  "SCRUBJAY_KEEPER=hc but hc is not installed"

section "it is read-only"
# An agent may run this unprompted, so it must never mutate a repo.
before="$(git -C "$MEM" rev-parse HEAD)$(git --git-dir="$BARE" rev-parse main)"
SCRUBJAY_MEMORY="$MEM" SCRUBJAY_MEMORY_REMOTE="$BARE" doctor >/dev/null 2>&1
assert_eq "neither the clone nor the archive moved" \
  "$before" "$(git -C "$MEM" rev-parse HEAD)$(git --git-dir="$BARE" rev-parse main)"

finish
