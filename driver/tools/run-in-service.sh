#!/bin/sh
# Runs a command under PersonalInputService's permissions and streams its output.
#   tools/run-in-service.sh <program> [args...]
APP="$HOME/Applications/PersonalInputService.app"
LOG="$(cd "$(dirname "$0")/.." && pwd)/build/run.log"
rm -f "$LOG"; touch "$LOG"
open -n "$APP" --stdout "$LOG" --stderr "$LOG" --args --run /bin/sh -c '"$0" "$@"; echo "__exit__ $?"' "$@"
shown=0
while :; do
  n=$(wc -l < "$LOG")
  if [ "$n" -gt "$shown" ]; then
    sed -n "$((shown + 1)),${n}p" "$LOG" | grep -v '^__exit__'
    shown=$n
  fi
  code=$(sed -n 's/^__exit__ //p' "$LOG")
  [ -n "$code" ] && exit "$code"
  sleep 0.2
done
