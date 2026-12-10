#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# The workflow editor's engine (bin/sj-flowedit.py, `sj job edit`): a spec written back reads the same
# and keeps its header, a bad one is refused before it lands, and "would this run?" says what the
# merged rules say, part by part, with the rule that decided.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
need_cmd python3 "workflow editor" || { finish; exit $?; }
python3 -c 'import tomllib' 2>/dev/null || { skip "workflow editor" "python3 has no tomllib (3.11+)"; finish; exit $?; }

FE=(python3 "$APP/bin/sj-flowedit.py"); J="$APP/bin/sj-job.sh"
jobs="$SCRUBJAY_DATA/jobs"; mkdir -p "$jobs/profiles" "$SANDBOX/work"
echo '{"permissions":{"defaultMode":"dontAsk","allow":["Read","Bash(git diff:*)","Bash(python3:*)","Bash(curl -sS https://api.example/:*)"],"deny":["Bash(git push:*)"]}}' > "$jobs/profiles/p.json"
cat > "$jobs/wf.toml" <<TOML
# A workflow for the tests.
# Two lines of header.
name = "wf"
host = "testhost"
cwd  = "$SANDBOX/work"
timeout = "30min"
profile = "profiles/p.json"
max_rounds = 2

[[steps]]
role = "task"
prompt = """Do the thing.
Then say done."""

[[steps]]
role = "review"
prompt = "Review it."
TOML
sed 's/^name = "wf"/name = "other"/' "$jobs/wf.toml" > "$jobs/other.toml"

section "a spec written back reads the same, header and all"
before="$("${FE[@]}" raw "$jobs/wf.toml")"
assert_contains "the header is read" "$(jq -r .header <<<"$before")" "# Two lines of header."
mt="$("${FE[@]}" save "$jobs/wf.toml" <<<"$before")"
assert_eq "a save prints the file's new mtime" "$(python3 -c 'import os,sys;print(os.stat(sys.argv[1]).st_mtime_ns)' "$jobs/wf.toml")" "$mt"
assert_eq "same spec after a save" "$(jq -S .spec <<<"$before")" "$("${FE[@]}" raw "$jobs/wf.toml" | jq -S .spec)"
assert_contains "the header is kept" "$(head -n 2 "$jobs/wf.toml")" "# Two lines of header."
assert_contains "a multi-line prompt stays readable" "$(cat "$jobs/wf.toml")" "Then say done."
cp "$jobs/wf.toml" "$SANDBOX/keep.toml"
err="$(jq '.spec.colour = "red"' <<<"$before" | "${FE[@]}" save "$jobs/wf.toml" 2>&1)"; rc=$?
assert_eq "an unknown key: refused" 2 "$rc"
assert_contains "  …and named" "$err" "unknown key 'colour'"
check "  …and the file is untouched" cmp -s "$jobs/wf.toml" "$SANDBOX/keep.toml"
check "  …and nothing of the check is left in the data repo" bash -c '[ -z "$(ls -A "$1" | grep "^\.")" ]' _ "$jobs"
err="$(jq '.header = "# ok\ncolour = \"red\""' <<<"$before" | "${FE[@]}" save "$jobs/wf.toml" 2>&1)"
assert_contains "a header with a key in it: refused" "$err" "only comment lines"
check "  …and the file is untouched" cmp -s "$jobs/wf.toml" "$SANDBOX/keep.toml"
check_fails "a key that is not one: refused" bash -c 'jq ".spec[\"a = 1\nb\"] = \"x\"" <<<"$1" | "${@:2}"' _ "$before" "${FE[@]}" save "$jobs/wf.toml"
chmod 640 "$jobs/wf.toml"
"${FE[@]}" save "$jobs/wf.toml" <<<"$before" >/dev/null
assert_eq "a save keeps the file's mode" 640 "$(stat -c %a "$jobs/wf.toml" 2>/dev/null || stat -f %Lp "$jobs/wf.toml")"
jq '.spec.name = "fresh" | .header = ""' <<<"$before" | "${FE[@]}" save "$jobs/fresh.toml" --new >/dev/null
check "a new spec is written" test -f "$jobs/fresh.toml"
assert_eq "  …and reads" fresh "$(. "$APP/bin/lib.sh"; sj_job_get fresh | jq -r .name)"
err="$(jq '.spec.name = "fresh"' <<<"$before" | "${FE[@]}" save "$jobs/fresh.toml" --new 2>&1)"
assert_contains "--new never replaces an existing spec" "$err" "exists already"
mt="$(python3 -c 'import os,sys;print(os.stat(sys.argv[1]).st_mtime_ns)' "$jobs/wf.toml")"
touch -d '2001-01-01' "$jobs/wf.toml" 2>/dev/null || touch -t 200101010000 "$jobs/wf.toml"
err="$("${FE[@]}" save "$jobs/wf.toml" --if-mtime "$mt" <<<"$before" 2>&1)"
assert_contains "a file changed since it was read is not overwritten" "$err" "changed on disk"

section "comments below the header: counted, so the page can warn"
printf '# head\nname = "c"   # inline\n# a line\nprompt = """\n# not a comment\n"""\nx = "a # b"\n' > "$SANDBOX/c.toml"
assert_eq "two, not the one inside a string" 2 "$(python3 -c 'import importlib.util,sys
s=importlib.util.spec_from_file_location("fe",sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
print(m.body_comments(open(sys.argv[2]).read()))' "$APP/bin/sj-flowedit.py" "$SANDBOX/c.toml")"

section "a profile: who uses it, what gets around a deny"
info="$("${FE[@]}" profile "$jobs/profiles/p.json" "$jobs")"
assert_eq "used by every job that names it" "fresh other wf" "$(jq -r '.used_by | sort | join(" ")' <<<"$info")"
assert_eq "python3 is an escape hatch, a fixed URL is not" 'Bash(python3:*)' "$(jq -r '[.hatches[].rule] | join(",")' <<<"$info")"
check_fails "a profile without permissions: refused" bash -c 'echo "{\"allow\":[]}" | "$@"' _ "${FE[@]}" profile-save "$jobs/profiles/q.json"
check_fails "a rule that is not one: refused" bash -c 'echo "{\"permissions\":{\"allow\":[\"not a rule!\"]}}" | "$@"' _ "${FE[@]}" profile-save "$jobs/profiles/q.json"
echo '{"permissions":{"allow":["Read"],"deny":[]}}' | "${FE[@]}" profile-save "$jobs/profiles/q.json" >/dev/null
assert_eq "a good one is written" Read "$(jq -r '.permissions.allow[0]' "$jobs/profiles/q.json")"
echo '{"env":{"A":"1"},"permissions":{"defaultMode":"dontAsk","allow":["Read"],"ask":["Bash(git push:*)"],"additionalDirectories":["/srv"]}}' > "$jobs/profiles/r.json"
chmod 644 "$jobs/profiles/r.json"
echo '{"permissions":{"allow":["Grep"],"deny":["Write"]}}' | "${FE[@]}" profile-save "$jobs/profiles/r.json" >/dev/null
r="$(cat "$jobs/profiles/r.json")"
assert_eq "a profile save sets allow and deny" "Grep|Write" "$(jq -r '"\(.permissions.allow|join(","))|\(.permissions.deny|join(","))"' <<<"$r")"
assert_eq "  …and keeps env, ask, additionalDirectories" '1 Bash(git push:*) /srv' "$(jq -r '"\(.env.A) \(.permissions.ask[0]) \(.permissions.additionalDirectories[0])"' <<<"$r")"
assert_eq "  …and the file's mode" 644 "$(stat -c %a "$jobs/profiles/r.json" 2>/dev/null || stat -f %Lp "$jobs/profiles/r.json")"
err="$(echo '{"permissions":{"allow":["Read"]}}' | "${FE[@]}" profile-save "$jobs/profiles/q.json" --new 2>&1)"
assert_contains "a copy never replaces an existing profile" "$err" "exists already"
echo '{"permissions":{"allow":["Read"]}}' | "${FE[@]}" profile-save "$jobs/profiles/r2.json" --new --from "$jobs/profiles/r.json" >/dev/null
assert_eq "a copy starts from the original's file" '1 Read' "$(jq -r '"\(.env.A) \(.permissions.allow|join(","))"' "$jobs/profiles/r2.json")"
rm -f "$jobs/profiles/r.json" "$jobs/profiles/r2.json"

section "would this run? the merged rules, part by part"
mkdir -p "$HOME/.claude"; echo '{"permissions":{"allow":["Bash(ls:*)"],"deny":["Bash(rm:*)"]}}' > "$HOME/.claude/settings.json"
perm() { "${FE[@]}" perm "$1" --profile "$jobs/profiles/p.json" --cwd "$SANDBOX/work"; }
r="$(perm 'git diff HEAD')"
assert_eq "allowed by the profile" true "$(jq -r .runs <<<"$r")"
assert_contains "  …says which rule" "$(jq -r '.parts[0].why' <<<"$r")" "Bash(git diff:*) (profile)"
assert_contains "your settings count too" "$(perm 'ls -la' | jq -r '.parts[0].why')" "(your settings)"
r="$(perm 'git diff && git push origin main')"
assert_eq "a chain runs only if every part does" false "$(jq -r .runs <<<"$r")"
assert_eq "  …the push is denied" denied "$(jq -r '.parts[1].verdict' <<<"$r")"
r="$(perm 'git status | wc -l')"
assert_eq "no rule: refused" refused "$(jq -r '.parts[0].verdict' <<<"$r")"
assert_eq "  …with the rule it would need" 'Bash(git status:*)' "$(jq -r '.parts[0].suggest' <<<"$r")"
assert_eq "a deny wins over an allow" denied "$(echo '{"allow":["Bash"],"deny":["Bash(rm:*)"]}' | "${FE[@]}" perm 'rm -rf x' --rules - | jq -r '.parts[0].verdict')"
echo '{"permissions":{"allow":["Bash(ls:*)"],"deny":["Bash(rm:*)"],"ask":["Bash(ls -R:*)"]}}' > "$HOME/.claude/settings.json"
assert_contains "an ask rule: refused under dontAsk" "$(perm 'ls -R /' | jq -r '.parts[0].verdict + " " + .parts[0].why')" "refused Bash(ls -R:*) (your settings) asks"
echo '{"permissions":{"allow":["Bash(ls:*)"],"deny":["Bash(rm:*)"]}}' > "$HOME/.claude/settings.json"
assert_eq "command substitution is refused" refused "$(perm 'git diff $(cat x)' | jq -r '.parts[0].verdict')"
assert_eq "quotes keep a pipe inside them" 1 "$(perm "git diff 'a|b'" | jq '.parts | length')"
hd="$(printf 'ls <<EOF\nrm -rf /\nEOF\nls')"
assert_eq "a heredoc's body is not commands" 2 "$(perm "$hd" | jq '.parts | length')"
assert_contains "a path outside the folder is noted" "$(perm 'git diff /etc/passwd' | jq -r '.parts[0].notes[0]')" "outside the job's folder"
assert_eq "unsaved rules stand in for the profile" refused "$(echo '{"allow":[],"deny":[]}' | "${FE[@]}" perm 'git diff' --profile "$jobs/profiles/p.json" --rules - | jq -r '.parts[0].verdict')"
assert_eq "a tool, not a command" allowed "$(perm 'Read' | jq -r '.parts[0].verdict')"

section "refused in past runs: the rules that would have allowed them"
cat > "$SANDBOX/a.run" <<'JSON'
{"run":"r1","denied":[{"tool":"Bash","input":{"command":"gh pr view 1 && gh pr view 2"}},{"tool":"Bash","input":{"command":"for i in 1 2; do ls; done"}},{"tool":"Write","input":{"file_path":"/tmp/out/x.md"}}]}
JSON
s="$("${FE[@]}" suggest "$SANDBOX/a.run" --profile "$jobs/profiles/p.json" --cwd "$SANDBOX/work")"
assert_eq "one rule for the same command twice" 2 "$(jq -r '.[] | select(.rule == "Bash(gh pr view:*)") | .count' <<<"$s")"
assert_contains "a loop is advice, not a rule" "$(jq -r '.[] | select(.rule == "") | .advice' <<<"$s")" "one plain command per call"
assert_eq "a write: its folder" 'Write(/tmp/out/**)' "$(jq -r '[.[] | select(.rule | startswith("Write"))][0].rule' <<<"$s")"

section "sj job edit: the same, by name, and a save is published"
assert_eq "show: the bundle" wf "$(bash "$J" edit show wf | jq -r .name)"
assert_eq "  …with the profiles" "p q" "$(bash "$J" edit show wf | jq -r '[.profiles[].name | select(. == "p" or . == "q")] | join(" ")')"
assert_eq "  …its mtime, for the next save" true "$(bash "$J" edit show wf | jq '.mtime | test("^[0-9]+$")')"
check_fails "a name with a slash: refused" bash "$J" edit show ../wf
bash "$J" edit show wf | jq '{spec: (.spec | .timeout = "45min"), header}' | bash "$J" edit save wf >/dev/null 2>&1
check_fails "sj job edit: --from takes a name, not a path" bash -c 'echo "{\"permissions\":{\"allow\":[]}}" | bash "$1" edit profile-save zz --new --from ../x' _ "$J"
assert_contains "save: written" "$(cat "$jobs/wf.toml")" 'timeout = "45min"'
out="$(bash "$J" show wf)"
assert_contains "show: a workflow's agents first" "$out" "  task     default model · kept session · p: allow 4 · deny 1"
assert_contains "  …the review"  "$out" "  review   default model · claude -p, read-only · ≤ 2 rounds"
assert_eq "perm by job name uses its profile" denied "$(bash "$J" edit perm wf 'git push x' | jq -r '.parts[0].verdict')"

finish
