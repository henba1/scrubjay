#!/usr/bin/env bash
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.

# sj shots — the newest screenshots, wherever this machine keeps them, as paths an agent can open.
#
#   usage: sj-shots.sh [N] [--paths]        N newest (default 3); --paths prints only the paths
#
# "I took a screenshot" should cost the agent one Read, not a search. Where screenshots land differs
# per machine (a laptop's Screenshots folder, a NAS share a phone uploads to, a drop folder), so each
# machine names its own in ~/.config/scrubjay/config:
#
#   SCRUBJAY_SHOTS="/path/one:/path/two"     folders to look in, newest file wins across all of them
#   SCRUBJAY_SHOTS_REMOTE="host:/path"       a folder on another machine, read over ssh and merged in;
#                                            what makes the newest N is copied to $SCRUBJAY_ASSETS/shots/
#
# Without SCRUBJAY_SHOTS it looks in ~/Pictures/Screenshots, ~/Screenshots and ~/Desktop. Only
# image files count (png jpg jpeg webp gif heic), one level deep. Each line: "<age>\t<path>", plus
# "\t<url>" when the file is in a folder Nextcloud shows (SCRUBJAY_VIEW_NEXTCLOUD{,_MAP}, as /sjview).
# A remote one's address is its path there, mapped the same way. Exit 0 with output, 1 when no
# screenshot was found, 2 usage. hooks/shots-hint.sh calls it.
set -uo pipefail
APP="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$APP/bin/lib.sh"
sj_load_config
export SCRUBJAY_VIEW_NEXTCLOUD="${SCRUBJAY_VIEW_NEXTCLOUD:-}" SCRUBJAY_VIEW_NEXTCLOUD_MAP="${SCRUBJAY_VIEW_NEXTCLOUD_MAP:-}"

n=3; paths_only=0
for a in "$@"; do
  case "$a" in
    --paths) paths_only=1 ;;
    -h|--help) awk 'NR>4 && /^#/ {sub(/^# ?/,""); print; next} NR>4 {exit}' "${BASH_SOURCE[0]}"; exit 0 ;;
    ''|*[!0-9]*) echo "sj shots: unknown argument '$a'" >&2; exit 2 ;;
    *) n="$a" ;;
  esac
done
[ "$n" -ge 1 ] 2>/dev/null || { echo "sj shots: N must be 1 or more" >&2; exit 2; }

# Image files one level deep, newest first: "<epoch>\t<path>".
newest_in() {  # newest_in <dir>…
  local d f
  for d in "$@"; do
    [ -d "$d" ] || continue
    find "$d" -maxdepth 1 -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \
      -o -iname '*.webp' -o -iname '*.gif' -o -iname '*.heic' \) 2>/dev/null \
      | while IFS= read -r f; do printf '%s\t%s\n' "$(sj_mtime "$f")" "$f"; done
  done | sort -rn
}

age() {  # age <epoch> → "3 min ago"
  local s=$(( $(date +%s) - $1 ))
  if   [ "$s" -lt 60 ];    then printf 'just now'
  elif [ "$s" -lt 3600 ];  then printf '%d min ago' $((s / 60))
  elif [ "$s" -lt 86400 ]; then printf '%d h ago' $((s / 3600))
  else                          printf '%d days ago' $((s / 86400)); fi
}

emit() {  # emit < "<epoch>\t<path to open>\t<path whose Nextcloud address to give>\t<check 0|1>"
  local t p o c i rows=() url
  while IFS="$(printf '\t')" read -r t p o c; do [ -n "$p" ] && rows+=("$t"$'\t'"$p"$'\t'"$o"$'\t'"$c"); done
  [ "${#rows[@]}" -gt 0 ] || return 1
  for i in "${!rows[@]}"; do
    IFS="$(printf '\t')" read -r t p o c <<<"${rows[$i]}"
    if [ "$paths_only" = 1 ]; then printf '%s\n' "$p"; continue; fi
    url=""
    if [ -n "$SCRUBJAY_VIEW_NEXTCLOUD" ] && sj_has python3; then
      if [ "$c" = 1 ]; then url="$(python3 "$APP/bin/sj-cloudlink.py" "$o" 2>/dev/null)"
      else url="$(python3 "$APP/bin/sj-cloudlink.py" --no-check "$o" 2>/dev/null)"; fi
    fi
    printf '%s\t%s%s\n' "$(age "$t")" "$p" "${url:+$'\t'$url}"
  done
}

dirs=()
if [ -n "${SCRUBJAY_SHOTS:-}" ]; then
  IFS=: read -r -a dirs <<<"$SCRUBJAY_SHOTS"
else
  dirs=("$HOME/Pictures/Screenshots" "$HOME/Screenshots" "$HOME/Desktop")
fi
remote="${SCRUBJAY_SHOTS_REMOTE:-}"
[ -n "$remote" ] && [ "${remote#*:}" = "$remote" ] && { echo "sj shots: SCRUBJAY_SHOTS_REMOTE must be host:/path" >&2; exit 2; }

# Candidates from both sides: "<epoch>\t<where>\t<path>", where = L (here) or R (the remote folder).
local_rows() { newest_in "${dirs[@]}" | head -n "$n" | sed 's/\t/\tL\t/'; }
remote_rows() {
  [ -n "$remote" ] || return 0
  local host="${remote%%:*}" rdir="${remote#*:}"
  # The far side prints "<epoch>\t<name>" for its newest N; GNU stat first, BSD stat after.
  # shellcheck disable=SC2016  # expands on the far side
  local list='cd "$1" 2>/dev/null || exit 1
for f in *; do case "$f" in *.[Pp][Nn][Gg]|*.[Jj][Pp][Gg]|*.[Jj][Pp][Ee][Gg]|*.[Ww][Ee][Bb][Pp]|*.[Gg][Ii][Ff]|*.[Hh][Ee][Ii][Cc]) ;; *) continue ;; esac
  [ -f "$f" ] && printf "%s\t%s\n" "$(stat -c%Y "$f" 2>/dev/null || stat -f%m "$f")" "$f"; done | sort -rn | head -n "$2"'
  sj_timeout 15 "${SSH[@]}" "$host" sh -c "$(printf '%q' "$list")" shots "$(printf '%q' "$rdir")" "$n" \
    | awk -F '\t' -v d="${rdir%/}" 'NF == 2 { print $1 "\tR\t" d "/" $2 }' \
    || echo "sj shots: could not list $remote" >&2
}
SSH=(ssh -n -o BatchMode=yes -o ConnectTimeout=4)  # -n: never eat the list a loop reads

picked="$( { local_rows; remote_rows; } | sort -rn | head -n "$n")"
[ -n "$picked" ] || { echo "sj shots: no screenshot in: ${dirs[*]}${remote:+ $remote}" >&2; exit 1; }

cache="${SCRUBJAY_ASSETS:-$HOME/.scrubjay/assets}/shots"
printf '%s\n' "$picked" | while IFS="$(printf '\t')" read -r t where path; do
  if [ "$where" = L ]; then printf '%s\t%s\t%s\t1\n' "$t" "$path" "$path"; continue; fi
  # Copied in, so the agent can open it like a local file; kept with the far side's time, so a
  # repeat call copies only what changed.
  mkdir -p "$cache" || continue
  local_copy="$cache/${path##*/}"
  if [ ! -f "$local_copy" ] || [ "$(sj_mtime "$local_copy")" != "$t" ]; then
    if ! { sj_timeout 30 "${SSH[@]}" "${remote%%:*}" cat "$(printf '%q' "$path")" > "$local_copy.part" \
           && mv "$local_copy.part" "$local_copy"; }; then
      rm -f "$local_copy.part"; continue
    fi
    touch -d "@$t" "$local_copy" 2>/dev/null || touch -t "$(date -r "$t" +%Y%m%d%H%M.%S)" "$local_copy" 2>/dev/null
  fi
  printf '%s\t%s\t%s\t0\n' "$t" "$local_copy" "$path"
done | emit
