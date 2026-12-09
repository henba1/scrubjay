#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# Config apply. The property that matters for every harness: idempotent, and additive — scrubjay
# owns its own keys and never clobbers config the user (or another tool) put there.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
sj_sandbox
. "$APP/bin/lib.sh"   # sj_adapter_call lives here; without it every apply below silently no-ops

section "opencode: apply is additive and idempotent"
cfg="$OPENCODE_CONFIG_DIR/opencode.json"
mkdir -p "$OPENCODE_CONFIG_DIR"
# A config the user already tuned: their theme, their own plugin, their own MCP server.
cat > "$cfg" <<'JSON'
{ "theme": "tokyonight", "model": "anthropic/claude-opus-4-8",
  "plugin": ["their-own-plugin"],
  "mcp": { "playwright": { "type": "local", "command": ["npx","-y","@playwright/mcp"] } } }
JSON

sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true

check "user's theme survives"        bash -c 'jq -e ".theme == \"tokyonight\"" "$1" >/dev/null' _ "$cfg"
check "user's model survives"        bash -c 'jq -e ".model == \"anthropic/claude-opus-4-8\"" "$1" >/dev/null' _ "$cfg"
check "user's own plugin survives"   bash -c 'jq -e ".plugin | index(\"their-own-plugin\")" "$1" >/dev/null' _ "$cfg"
check "user's own MCP server survives" bash -c 'jq -e ".mcp.playwright" "$1" >/dev/null' _ "$cfg"
check "scrubjay plugin was added"    bash -c 'jq -e ".plugin | map(test(\"scrubjay.js\")) | any" "$1" >/dev/null' _ "$cfg"
check "config is still valid JSON"   jq empty "$cfg"
check "commands were generated"      test -f "$OPENCODE_CONFIG_DIR/commands/sjrecall.md"

first="$(cat "$cfg")"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
assert_eq "a second apply changes nothing" "$first" "$(cat "$cfg")"

section "opencode: the TUI plugin lands in tui.json, beside the user's own"
tcfg="$OPENCODE_CONFIG_DIR/tui.json"
check "tui plugin was added"         bash -c 'jq -e ".plugin | map(test(\"scrubjay-tui.tsx\")) | any" "$1" >/dev/null' _ "$tcfg"
printf '{"theme":"x","plugin":["their-tui"]}\n' > "$tcfg"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
check "user's own tui plugin survives" bash -c 'jq -e ".plugin | index(\"their-tui\")" "$1" >/dev/null' _ "$tcfg"
check "user's tui keys survive"      bash -c 'jq -e ".theme == \"x\"" "$1" >/dev/null' _ "$tcfg"
tfirst="$(cat "$tcfg")"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
assert_eq "a second apply leaves tui.json alone" "$tfirst" "$(cat "$tcfg")"

section "opencode: an unparseable config is refused, not clobbered"
printf '{ this is not json ' > "$cfg"
out="$(sj_adapter_call opencode sjh_apply_config 2>&1)"; rc=$?
assert_eq "the broken file is left exactly as-is" "{ this is not json " "$(cat "$cfg")"
assert_eq "a refused config is a failure, not a skip" "1" "$rc"
assert_contains "the failure names the file" "$out" "FAIL  $cfg is not valid JSON"

section "SessionStart --report: a refused config shows as a failed step, with the file"
rep="$(SCRUBJAY_HARNESSES="claude opencode" bash "$APP/hooks/sync-session.sh" --report </dev/null 2>/dev/null)"
assert_contains "config step failed, naming the file" "$rep" "✗ config     $cfg is not valid JSON"
echo '{}' > "$cfg"

section "opencode: an unparseable tui.json fails the apply, left as-is"
printf '{ nope' > "$tcfg"
out="$(sj_adapter_call opencode sjh_apply_config 2>&1)"; rc=$?
assert_eq "tui.json is left exactly as-is" "{ nope" "$(cat "$tcfg")"
assert_eq "a refused tui.json is a failure" "1" "$rc"
assert_contains "the failure names tui.json" "$out" "FAIL  $tcfg is not valid JSON"
echo '{}' > "$tcfg"

section "codex: an unparseable hooks.json is refused as a failure"
mkdir -p "$CODEX_HOME"; printf '[ broken' > "$CODEX_HOME/hooks.json"
out="$(sj_adapter_call codex sjh_apply_config 2>&1)"; rc=$?
assert_eq "hooks.json is left exactly as-is" "[ broken" "$(cat "$CODEX_HOME/hooks.json")"
assert_eq "a refused hooks.json is a failure" "1" "$rc"
assert_contains "the failure names hooks.json" "$out" "FAIL  $CODEX_HOME/hooks.json is not valid JSON"
rm -f "$CODEX_HOME/hooks.json"

section "generated commands are translated into opencode's dialect"
rc="$OPENCODE_CONFIG_DIR/commands/sjrecall.md"
if [ -f "$rc" ]; then
  check "MCP tools namespaced sjmcp_ (not mcp__sjmcp__)" bash -c '! grep -q "mcp__sjmcp__" "$1"' _ "$rc"
  check "no allowed-tools frontmatter (opencode has no such key)" bash -c '! grep -q "^allowed-tools:" "$1"' _ "$rc"
else
  skip "command dialect checks" "sjrecall.md was not generated"
fi

section "opencode: data-repo settings (base + host overlay) merge under your own keys"
# base sets a shared default; the host overlay overrides it. A user key the data repo never mentions
# must survive; the host value must beat the base value.
printf '{"theme":"tokyonight","small_model":"user/should-be-overridden"}\n' > "$cfg"
mkdir -p "$SCRUBJAY_DATA/opencode" "$SCRUBJAY_DATA/hosts/testhost/opencode"
printf '{"share":{"a":1},"small_model":"base/model","plugin":["shared-plugin"]}\n' > "$SCRUBJAY_DATA/opencode/opencode.base.json"
printf '{"small_model":"host/model"}\n' > "$SCRUBJAY_DATA/hosts/testhost/opencode/opencode.json"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
check "user key the data repo never mentions survives" bash -c 'jq -e ".theme == \"tokyonight\"" "$1" >/dev/null' _ "$cfg"
check "base default is applied"                        bash -c 'jq -e ".share.a == 1" "$1" >/dev/null' _ "$cfg"
check "host overlay beats the base value"              bash -c 'jq -e ".small_model == \"host/model\"" "$1" >/dev/null' _ "$cfg"
check "base plugin is unioned in, user plugins kept"   bash -c 'jq -e ".plugin | index(\"shared-plugin\")" "$1" >/dev/null' _ "$cfg"

section "opencode: instructions point at the shared AGENTS.md exactly once, keeping the user's own"
printf '{"instructions":["/their/own/notes.md"]}\n' > "$cfg"
mkdir -p "$SCRUBJAY_DATA/shared"; printf '# shared\n' > "$SCRUBJAY_DATA/shared/AGENTS.md"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true   # twice: must not accumulate
check "the user's own instruction survives" bash -c 'jq -e ".instructions | index(\"/their/own/notes.md\")" "$1" >/dev/null' _ "$cfg"
n_agents="$(jq -r --arg p "$SCRUBJAY_DATA/shared/AGENTS.md" '[.instructions[] | select(. == $p)] | length' "$cfg")"
assert_eq "shared AGENTS.md is present exactly once after two syncs" "1" "$n_agents"

section "opencode: a Claude agent is translated into opencode's dialect"
mkdir -p "$SCRUBJAY_DATA/claude-md/agents"
cat > "$SCRUBJAY_DATA/claude-md/agents/test-runner.md" <<'AG'
---
name: test-runner
description: Runs the test suite and reports failures concisely.
tools: Bash, Read, Grep, Glob
model: sonnet
---
You are a focused test-runner subagent.
AG
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
ag="$OPENCODE_CONFIG_DIR/agent/test-runner.md"
if [ -f "$ag" ]; then
  agc="$(cat "$ag")"
  assert_contains "description is preserved" "$agc" "Runs the test suite and reports failures concisely."
  check "mode: subagent added"                   grep -qx 'mode: subagent' "$ag"
  check "no invented model: line"                bash -c '! grep -q "^model:" "$1"' _ "$ag"
  check "no name: line (opencode takes it from the filename)" bash -c '! grep -q "^name:" "$1"' _ "$ag"
  check "allowlisted tool -> permission allow"   grep -qE '^[[:space:]]+bash: allow' "$ag"
  check "read allowlisted -> allow"              grep -qE '^[[:space:]]+read: allow' "$ag"
  check "unlisted tool -> permission deny (edit)"   grep -qE '^[[:space:]]+edit: deny' "$ag"
  check "unlisted tool -> permission deny (write)"  grep -qE '^[[:space:]]+write: deny' "$ag"
  check "unlisted tool -> permission deny (task)"    grep -qE '^[[:space:]]+task: deny' "$ag"
  check "the body survives the translation"      grep -q 'focused test-runner subagent' "$ag"
else
  skip "agent translation checks" "test-runner.md was not generated under agent/"
fi

section "opencode: a personal command overrides the app command on a name clash"
mkdir -p "$SCRUBJAY_DATA/claude-md/commands"
printf -- '---\ndescription: personal override\n---\nMINE-WINS marker\n' > "$SCRUBJAY_DATA/claude-md/commands/sjrecall.md"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
check "data-repo command wins over the app's" grep -q 'MINE-WINS marker' "$OPENCODE_CONFIG_DIR/commands/sjrecall.md"

section "claude: skills, output styles and the shared rule are linked into ~/.claude"
# Skills are DIRECTORIES (<name>/SKILL.md + bundles), which is why they need their own linker —
# the per-file one that handles commands would never see them.
mkdir -p "$SCRUBJAY_DATA/claude-md/skills/deploy" "$SCRUBJAY_DATA/claude-md/output-styles"
printf -- '---\nname: deploy\ndescription: Ship it.\n---\nSteps.\n' > "$SCRUBJAY_DATA/claude-md/skills/deploy/SKILL.md"
printf 'reference.md content\n' > "$SCRUBJAY_DATA/claude-md/skills/deploy/reference.md"
printf -- '---\nname: terse\n---\nBe brief.\n' > "$SCRUBJAY_DATA/claude-md/output-styles/terse.md"
# A skill the user made on THIS machine only: sync must never eat it.
mkdir -p "$CLAUDE_CONFIG_DIR/skills/machine-local"
printf -- '---\nname: machine-local\n---\nLocal.\n' > "$CLAUDE_CONFIG_DIR/skills/machine-local/SKILL.md"

bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true

check "skill dir is linked"                  test -L "$CLAUDE_CONFIG_DIR/skills/deploy"
check "SKILL.md resolves through the link"   test -f "$CLAUDE_CONFIG_DIR/skills/deploy/SKILL.md"
check "bundled files come with it"           test -f "$CLAUDE_CONFIG_DIR/skills/deploy/reference.md"
check "a machine-local skill survives"       test -f "$CLAUDE_CONFIG_DIR/skills/machine-local/SKILL.md"
check "output style is linked"               test -L "$CLAUDE_CONFIG_DIR/output-styles/terse.md"
check "shared AGENTS.md lands as a user rule" test -L "$CLAUDE_CONFIG_DIR/rules/shared-agents.md"
check "the rule resolves to the data repo"   test -f "$CLAUDE_CONFIG_DIR/rules/shared-agents.md"
check "commands still link (no regression)"  test -L "$CLAUDE_CONFIG_DIR/commands/sjrecall.md"

# A sync runs at SessionStart while Claude Code reads ~/.claude/commands: a link that is already
# right must not be removed and re-made, or a session can start without it.
cmds_before="$(ls -li "$CLAUDE_CONFIG_DIR/commands")"
ln -s "$SCRUBJAY_DATA/claude-md/commands/gone.md" "$CLAUDE_CONFIG_DIR/commands/gone.md"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
assert_eq "a re-sync leaves correct command links in place (same inodes)" "$cmds_before" "$(ls -li "$CLAUDE_CONFIG_DIR/commands")"
check "a link whose source is gone is retracted" bash -c '! test -L "$1"' _ "$CLAUDE_CONFIG_DIR/commands/gone.md"
check "no temp link is left behind" bash -c '! ls -a "$1" | grep -q "^\.sj-link"' _ "$CLAUDE_CONFIG_DIR/commands"
# A temp from a sync that died is swept; one from a sync still running is not.
mkdir -p "$CLAUDE_CONFIG_DIR/.sj-link-tmp"
ln -s /nowhere "$CLAUDE_CONFIG_DIR/.sj-link-tmp/.sj-link.999999.x.md"
ln -s /nowhere "$CLAUDE_CONFIG_DIR/.sj-link-tmp/.sj-link.$$.y.md"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "a dead sync's temp is swept"     bash -c '! test -L "$1"' _ "$CLAUDE_CONFIG_DIR/.sj-link-tmp/.sj-link.999999.x.md"
check "a live sync's temp is left alone" test -L "$CLAUDE_CONFIG_DIR/.sj-link-tmp/.sj-link.$$.y.md"
rm -f "$CLAUDE_CONFIG_DIR/.sj-link-tmp/.sj-link.$$.y.md"

before="$(ls -l "$CLAUDE_CONFIG_DIR/skills" "$CLAUDE_CONFIG_DIR/output-styles")"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
assert_eq "a second sync changes nothing" "$before" "$(ls -l "$CLAUDE_CONFIG_DIR/skills" "$CLAUDE_CONFIG_DIR/output-styles")"

# A skill whose source moves is renamed over in place (same name, new target), never left missing.
mkdir -p "$SANDBOX/alt/deploy"; printf -- '---\nname: deploy\n---\nAlt.\n' > "$SANDBOX/alt/deploy/SKILL.md"
. "$APP/bin/lib.sh"
( CLAUDE_DIR="$CLAUDE_CONFIG_DIR"; eval "$(sed -n '/^_link_converge()/,/^}/p' "$APP/bin/claude-sync.sh")"
  _link_converge "$CLAUDE_CONFIG_DIR/skills" directory "$SCRUBJAY_DATA/claude-md/skills" "$SANDBOX/alt" )
assert_eq "a retargeted skill link points at the new source" "$SANDBOX/alt/deploy" "$(readlink "$CLAUDE_CONFIG_DIR/skills/deploy")"
check "and was not moved INTO the old one" bash -c '! test -L "$1/deploy"' _ "$SCRUBJAY_DATA/claude-md/skills/deploy"
# A plain FILE of the same name in a later source does not shadow a skill directory.
rm -rf "$SANDBOX/alt/deploy"; printf 'not a skill\n' > "$SANDBOX/alt/deploy"
( eval "$(sed -n '/^_link_converge()/,/^}/p' "$APP/bin/claude-sync.sh")"
  _link_converge "$CLAUDE_CONFIG_DIR/skills" directory "$SCRUBJAY_DATA/claude-md/skills" "$SANDBOX/alt" )
assert_eq "a same-named file elsewhere does not unlink the skill" "$SCRUBJAY_DATA/claude-md/skills/deploy" "$(readlink "$CLAUDE_CONFIG_DIR/skills/deploy")"
rm -rf "$SANDBOX/alt"

# Delete the source: our link must be retracted, not left dangling.
rm -rf "$SCRUBJAY_DATA/claude-md/skills/deploy"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "a removed skill's link is retracted"  bash -c '! test -e "$1"' _ "$CLAUDE_CONFIG_DIR/skills/deploy"
check "the machine-local skill is still there" test -f "$CLAUDE_CONFIG_DIR/skills/machine-local/SKILL.md"

section "claude: the per-turn publish (Stop -> log-session) is registered once"
# The app registers it, not the data repo: a data repo seeded before it existed must get it too.
settings="$CLAUDE_CONFIG_DIR/settings.json"
git -C "$SCRUBJAY_DATA" init -q   # sync configures the data repo's git before it merges settings
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
stops='[.hooks.Stop[]?.hooks[]?.command] | map(select(test("log-session"))) | length'
check "Stop -> log-session registered"  bash -c 'jq -e "$0 == 1" "$1" >/dev/null' "$stops" "$settings"
check "SessionEnd still registered"     bash -c 'jq -e "[.hooks.SessionEnd[].hooks[].command] | map(test(\"log-session\")) | any" "$1" >/dev/null' _ "$settings"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "a second sync adds no second one" bash -c 'jq -e "$0 == 1" "$1" >/dev/null' "$stops" "$settings"
perms='[.hooks.PermissionRequest[]?.hooks[]? | select(.command | test("live-session")) | select(.async == true)] | length'
check "PermissionRequest -> live-session registered once, async" bash -c 'jq -e "$0 == 1" "$1" >/dev/null' "$perms" "$settings"
dupes='[.hooks.SessionStart[]?.hooks[]? | select(.command | test("dupe-guard")) | select(.async != true)] | length'
check "SessionStart -> dupe-guard registered once, not async" bash -c 'jq -e "$0 == 1" "$1" >/dev/null' "$dupes" "$settings"
guard='[.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]? | select(.command | test("push-guard")) | select(.async != true)] | length'
check "PreToolUse(Bash) -> push-guard registered once, not async" bash -c 'jq -e "$0 == 1" "$1" >/dev/null' "$guard" "$settings"
check "next to sync-session, not instead of it" bash -c 'jq -e "[.hooks.SessionStart[].hooks[].command] | map(test(\"sync-session\")) | any" "$1" >/dev/null' _ "$settings"
SCRUBJAY_TURN_PUBLISH=0 bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "SCRUBJAY_TURN_PUBLISH=0 leaves it out" bash -c 'jq -e "$0 == 0" "$1" >/dev/null' "$stops" "$settings"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true

section "claude: a marketplace checked out without lastUpdated gets one back"
# The data repo's clean filter strips lastUpdated, so a checkout lacks it, and Claude Code then
# refuses the whole file. Sync restores a placeholder in the working copy; the repo stays stripped.
km="$SCRUBJAY_DATA/claude-md/plugins/known_marketplaces.json"
mkdir -p "$(dirname "$km")" "$CLAUDE_CONFIG_DIR/plugins"
printf '{"m1":{"source":{"source":"github","repo":"o/r"}},"m2":{"source":{"source":"github","repo":"o/s"},"lastUpdated":"2026-11-01T00:00:00.000Z"}}\n' > "$km"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "a missing lastUpdated is restored"  bash -c 'jq -e ".m1.lastUpdated | type == \"string\"" "$1" >/dev/null' _ "$km"
check "a present lastUpdated is kept"     bash -c 'jq -e ".m2.lastUpdated == \"2026-11-01T00:00:00.000Z\"" "$1" >/dev/null' _ "$km"
check "the source survives"               bash -c 'jq -e ".m1.source.repo == \"o/r\"" "$1" >/dev/null' _ "$km"
check "the claude dir still links to it"     test -L "$CLAUDE_CONFIG_DIR/plugins/known_marketplaces.json"

section "claude: a plugin installed here survives the settings rebuild"
# `claude plugin install` writes into settings.json, which sync rebuilds from the data repo.
jq '.enabledPlugins = {"mod@mkt": true, "off@mkt": true} | .extraKnownMarketplaces = {mkt: {source: {source: "github", repo: "o/mkt"}}}' \
  "$settings" > "$settings.new" && mv "$settings.new" "$settings"
hj="$SCRUBJAY_DATA/hosts/testhost/claude/settings.json"; hj_had=0; [ -f "$hj" ] && { hj_had=1; cp "$hj" "$hj.orig"; }
echo '{"enabledPlugins": {"off@mkt": false}}' > "$hj"
bash "$APP/bin/claude-sync.sh" >/dev/null 2>&1 || true
check "the installed plugin stays enabled"   bash -c 'jq -e ".enabledPlugins[\"mod@mkt\"] == true" "$1" >/dev/null' _ "$settings"
check "its marketplace stays known"          bash -c 'jq -e ".extraKnownMarketplaces.mkt.source.repo == \"o/mkt\"" "$1" >/dev/null' _ "$settings"
check "the data repo wins where it names one" bash -c 'jq -e ".enabledPlugins[\"off@mkt\"] == false" "$1" >/dev/null' _ "$settings"
check "the hooks are still the data repo's"  bash -c 'jq -e ".hooks.SessionEnd" "$1" >/dev/null' _ "$settings"
if [ "$hj_had" = 1 ]; then mv "$hj.orig" "$hj"; else rm -f "$hj"; fi

section "opencode: skills are linked into opencode's own dir too"
mkdir -p "$SCRUBJAY_DATA/claude-md/skills/deploy"
printf -- '---\nname: deploy\ndescription: Ship it.\n---\nSteps.\n' > "$SCRUBJAY_DATA/claude-md/skills/deploy/SKILL.md"
sj_adapter_call opencode sjh_apply_config >/dev/null 2>&1 || true
check "skill linked into opencode"           test -L "$OPENCODE_CONFIG_DIR/skills/deploy"
check "SKILL.md resolves there"              test -f "$OPENCODE_CONFIG_DIR/skills/deploy/SKILL.md"

section "codex: hooks.json registration is additive and idempotent"
hooks="$CODEX_HOME/hooks.json"
mkdir -p "$CODEX_HOME"
echo '{"hooks":{"PreToolUse":[{"matcher":"shell","hooks":[{"type":"command","command":"/usr/local/bin/audit.py"}]}]}}' > "$hooks"

sj_adapter_call codex sjh_apply_config >/dev/null 2>&1 || true
check "user's PreToolUse hook survives" bash -c 'jq -e ".hooks.PreToolUse[0].hooks[0].command == \"/usr/local/bin/audit.py\"" "$1" >/dev/null' _ "$hooks"
check "SessionStart -> sync-session registered" bash -c 'jq -e "[.hooks.SessionStart[].hooks[].command] | map(test(\"sync-session\")) | any" "$1" >/dev/null' _ "$hooks"
check "Stop -> log-session registered"          bash -c 'jq -e "[.hooks.Stop[].hooks[].command] | map(test(\"log-session\")) | any" "$1" >/dev/null' _ "$hooks"
check "our commands carry SCRUBJAY_HARNESS=codex" bash -c 'jq -e "[.hooks.SessionStart[].hooks[].command] | map(test(\"SCRUBJAY_HARNESS=codex\")) | any" "$1" >/dev/null' _ "$hooks"

first="$(cat "$hooks")"
sj_adapter_call codex sjh_apply_config >/dev/null 2>&1 || true
assert_eq "a second apply changes nothing (no duplicate hooks)" "$first" "$(cat "$hooks")"

finish
