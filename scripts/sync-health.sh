#!/bin/bash
# Sync health after every install (Dec 14 2026): one row per item on every device, and
# every device holding the same number of items. Doubled items reached the iPhone and
# iPad three times on Dec 14 before anyone saw them; this catches them first.
#
#   scripts/sync-health.sh [expected-count]
#
# iPad and iPhone: their store is copied with devicectl (no sudo; the app's data must be
# reachable, the device unlocked). Mac: the shell can't open the app's sandbox, so the
# installed app prints the same numbers itself (`Senapso -syncHealth`, then quits).
# Exits 1 when a device has two rows for one id, or the devices disagree on the count.
set -uo pipefail

EXPECTED="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
SQL="$HERE/sync-health.sql"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
DEVICES=("iPad:00008132-001E68390199801C" "iPhone:00008140-001231A11813C01C")
MAC_APP="${SENAPSO_MAC_APP:-/Applications/Senapso.app/Contents/MacOS/Senapso}"

printf "%-7s %7s %7s %11s %13s %14s  %s\n" device rows ids not-in-icloud deletes-unsent waiting-delete "last change (UTC)"
bad=0
counts=()

report() { # name, "rows|ids|unexported|orphans|deletes|last"
  local name="$1" line="$2"
  IFS='|' read -r rows ids unexported orphans deletes last <<<"$line"
  local note=""
  if [[ "$rows" != "$ids" ]]; then note="  DOUBLED: $((rows - ids)) extra rows"; bad=1; fi
  if [[ -n "$EXPECTED" && "$ids" != "$EXPECTED" ]]; then note="$note  expected $EXPECTED"; bad=1; fi
  printf "%-7s %7s %7s %11s %13s %14s  %s%s\n" "$name" "$rows" "$ids" "$unexported" "$orphans" "$deletes" "$last" "$note"
  counts+=("$ids")
}

for entry in "${DEVICES[@]}"; do
  name="${entry%%:*}"; id="${entry#*:}"
  dir="$WORK/$name"; mkdir -p "$dir"
  ok=1
  for f in default.store default.store-wal default.store-shm; do
    xcrun devicectl device copy from --device "$id" --domain-type appGroupDataContainer \
      --domain-identifier group.com.arjunphlox.Senapso \
      --source "Library/Application Support/$f" --destination "$dir/$f" >/dev/null 2>&1 \
      || { [[ "$f" == default.store ]] && ok=0; }
  done
  if [[ $ok == 0 ]]; then printf "%-7s unreachable (locked, asleep or not connected)\n" "$name"; bad=1; continue; fi
  line="$(sqlite3 "$dir/default.store" < "$SQL" 2>/dev/null)"
  if [[ -z "$line" ]]; then printf "%-7s store copied but could not be read\n" "$name"; bad=1; continue; fi
  report "$name" "$line"
done

if [[ -x "$MAC_APP" ]]; then
  line="$("$MAC_APP" -syncHealth 2>/dev/null | grep -E '^[0-9]+\|' | tail -1)"
  if [[ -n "$line" ]]; then report "Mac" "$line"; else echo "Mac     no answer from $MAC_APP -syncHealth (older build?)"; bad=1; fi
fi

if [[ ${#counts[@]} -gt 1 ]] && [[ $(printf "%s\n" "${counts[@]}" | sort -u | wc -l) -gt 1 ]]; then
  echo "MISMATCH: devices hold different counts (${counts[*]}); iCloud may still be catching up, run again in a few minutes"
  bad=1
fi
[[ $bad == 0 ]] && echo "OK: one row per item everywhere"
exit $bad
