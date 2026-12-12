#!/bin/zsh
# Launch-idle guard: a built QuotaVadis.app must go quiet after launch. 0.7.0-dev hung there — the menu bar label's
# TimelineView rebuilt its schedule on every evaluation and MenuBarExtra re-set the status image forever (main thread at
# 100 %, no status item). See Tests/QuotaCoreTests/MenuBarLabelClockGuardTests.swift.
#
# Usage: Scripts/check-launch-idle.sh /path/to/QuotaVadis.app [-defaultsKey value ...]
#   Everything after the app path goes to the app as launch arguments (`open -n --args`), i.e. the NSArgumentDomain:
#   it overrides defaults for this run only. The app may still write its preferences while it runs (a refresh migrates
#   a legacy cap pin, for one), so its domain is exported first and imported back once the process has quit (deleted
#   again if it did not exist). With no arguments a bars layout is used:
#     -menuBarDisplayStyle bars -menuBarBarSources '("claude|primary","codex|primary")'
#     -menuBarPercentPlacement inside -menuBarShowVendorIcons NO -qv.menubarStyle classic
# Waits ~10 s, samples the new process's CPU (ps pcpu) three times a second apart and fails when the average is over
# 40 %. The launched process is identified by a one-off token passed as an extra launch argument
# (-qv.launchIdleToken), so only that process is measured and quit, never another copy. Because the preferences
# domain is restored wholesale, the check refuses to run while any app with the same bundle identifier is already
# running (quit it first): its changes during the check would otherwise be overwritten. Runs are serialized by a lock.
set -euo pipefail
zmodload zsh/system
LOCK="${TMPDIR:-/tmp}/qv-check-launch-idle.lock"
: >>"$LOCK"
zsystem flock -t 300 "$LOCK" || { echo "Could not take $LOCK (another check still running?)" >&2; exit 2; }

APP=${1:?usage: $0 /path/to/QuotaVadis.app [-defaultsKey value ...]}
shift
APP=${APP:A}
[[ -d $APP ]] || { echo "No app at $APP" >&2; exit 2; }
(( $# )) || set -- -menuBarDisplayStyle bars -menuBarBarSources '("claude|primary","codex|primary")' \
  -menuBarPercentPlacement inside -menuBarShowVendorIcons NO -qv.menubarStyle classic

EXE="$APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
BID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")
LIMIT=40
TOKEN="qv-launch-idle-$$-$RANDOM$RANDOM"
if [[ -n $(lsappinfo find bundleid="$BID") ]]; then
  echo "$BID is already running; quit it first (the check restores its preferences domain afterwards)" >&2; exit 2
fi

BACKUP=$(mktemp -t qv-prefs)
had_prefs=0
defaults read "$BID" >/dev/null 2>&1 && { defaults export "$BID" "$BACKUP"; had_prefs=1; }
PID=""
cleanup() {
  if [[ -n $PID ]]; then
    kill $PID 2>/dev/null || true
    for _ in {1..50}; do kill -0 $PID 2>/dev/null || break; sleep 0.2; done
  fi
  if (( had_prefs )); then defaults import "$BID" "$BACKUP"; else defaults delete "$BID" >/dev/null 2>&1 || true; fi
  rm -f "$BACKUP"
}
trap cleanup EXIT

open -n "$APP" --args -qv.launchIdleToken "$TOKEN" "$@"

for _ in {1..20}; do
  # awk reads to the end rather than exiting at the match: an early exit can SIGPIPE ps, fatal under pipefail.
  PID=$(ps -axww -o pid=,args= | awk -v exe="$EXE" -v tok="$TOKEN" '{ pid = $1; sub(/^ *[0-9]+ +/, "") } !found && index($0, exe " ") == 1 && index($0, tok) { print pid; found = 1 }')
  [[ -n $PID ]] && break
  sleep 0.5
done
[[ -n $PID ]] || { echo "FAIL: $EXE did not start" >&2; exit 1; }

sleep 10
total=0
for i in 1 2 3; do
  cpu=$(ps -p $PID -o pcpu= | tr -d ' ')
  [[ -n $cpu ]] || { echo "FAIL: pid $PID exited during the check" >&2; exit 1; }
  echo "sample $i: ${cpu} % CPU"
  total=$(( total + cpu ))
  (( i < 3 )) && sleep 1
done
avg=$(( total / 3.0 ))
if (( avg > LIMIT )); then
  printf 'FAIL: pid %s averaged %.1f %% CPU 10 s after launch (limit %s %%) — likely a launch update loop\n' $PID $avg $LIMIT >&2
  exit 1
fi
printf 'OK: pid %s averaged %.1f %% CPU after launch (limit %s %%)\n' $PID $avg $LIMIT
