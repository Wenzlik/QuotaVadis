#!/bin/zsh
# Launch-idle guard: a built QuotaVadis.app must go quiet after launch. 0.7.0-dev hung there — the menu bar label's
# TimelineView rebuilt its schedule on every evaluation and MenuBarExtra re-set the status image forever (main thread at
# 100 %, no status item). See Tests/QuotaCoreTests/MenuBarLabelClockGuardTests.swift.
#
# Usage: Scripts/check-launch-idle.sh /path/to/QuotaVadis.app [-defaultsKey value ...]
#   Everything after the app path goes to the app as launch arguments (`open -n --args`), i.e. the NSArgumentDomain:
#   it overrides defaults for this run only and never writes the real preferences. With none, a bars layout is used:
#     -menuBarDisplayStyle bars -menuBarBarSources '("claude|primary","codex|primary")'
#     -menuBarPercentPlacement inside -menuBarShowVendorIcons NO -qv.menubarStyle classic
# Waits ~10 s, samples the new process's CPU (ps pcpu) three times a second apart and fails when the average is over
# 40 %. Only the process this script launched (matched by its executable path, absent before launch) is quit, never
# another running copy.
set -euo pipefail

APP=${1:?usage: $0 /path/to/QuotaVadis.app [-defaultsKey value ...]}
shift
APP=${APP:A}
[[ -d $APP ]] || { echo "No app at $APP" >&2; exit 2; }
(( $# )) || set -- -menuBarDisplayStyle bars -menuBarBarSources '("claude|primary","codex|primary")' \
  -menuBarPercentPlacement inside -menuBarShowVendorIcons NO -qv.menubarStyle classic

EXE="$APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
LIMIT=40
pids_of_exe() { ps -axo pid=,comm= | awk -v exe="$EXE" '{ pid = $1; sub(/^ *[0-9]+ +/, ""); if ($0 == exe) print pid }'; }

before=($(pids_of_exe))
open -n "$APP" --args "$@"

PID=""
for _ in {1..20}; do
  for p in $(pids_of_exe); do (( ${before[(Ie)$p]} )) || PID=$p; done
  [[ -n $PID ]] && break
  sleep 0.5
done
[[ -n $PID ]] || { echo "FAIL: $EXE did not start" >&2; exit 1; }
trap 'kill $PID 2>/dev/null || true' EXIT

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
