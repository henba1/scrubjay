#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# UserPromptSubmit: a prompt that mentions a screenshot gets the newest ones' paths as context.
#
# "I took a screenshot, look at it" should cost the agent one Read, not a search through the disk.
# When the prompt names a screenshot (screenshot, screen shot, screengrab, snip, Bildschirmfoto), this
# runs bin/sj-shots.sh and hands the model the newest three: their age, path and Nextcloud address.
# Any other prompt: one pattern match, no output. It never fails and never blocks a prompt: any error
# is silence. SCRUBJAY_SHOTS_HOOK=0 in ~/.config/scrubjay/config turns it off. bin/claude-sync.sh
# registers it.
[ "${SCRUBJAY_NO_HOOKS:-0}" = "1" ] && exit 0
input="$(cat 2>/dev/null)" || exit 0
command -v jq >/dev/null 2>&1 || exit 0
prompt="$(printf '%s' "$input" | jq -r '.prompt // empty' 2>/dev/null)" || exit 0
shopt -s nocasematch
re='(screen[ -]?shots?|screengrab|screencap|bildschirmfoto|(^|[^a-z])snip([^a-z]|$))'
[[ "$prompt" =~ $re ]] || exit 0
shopt -u nocasematch
APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)" || exit 0
. "$APP/bin/lib.sh" 2>/dev/null || exit 0
sj_load_config 2>/dev/null
[ "${SCRUBJAY_SHOTS_HOOK:-1}" = "0" ] && exit 0
shots="$(sj_timeout 20 bash "$APP/bin/sj-shots.sh" 3 2>&1)" || {
  ctx="The prompt mentions a screenshot, but bin/sj-shots.sh found none on this machine: $shots"
  jq -cn --arg c "$ctx" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}'
  exit 0
}
ctx="The prompt mentions a screenshot. The newest screenshots on this machine (age, path, Nextcloud link when the folder is shared there), newest first:
$shots
Open the newest with Read unless the prompt points at another; there is no need to search. When you name one of these files to the user, give its Nextcloud link if it has one."
jq -cn --arg c "$ctx" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}'
