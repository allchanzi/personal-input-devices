#!/bin/sh
# Interactive LED test. Run via: make -C driver ledtest
B="$(cd "$(dirname "$0")/../build" && pwd)"
step() { echo; echo "=== $1"; shift; "$B/razercmd" "$@" | sed 's/^/    /'; sleep 5; }
step "whole keypad RED (static)" static ff0000
step "whole keypad BLUE (static)" static 0000ff
step "per-key frame: ALL keys GREEN" frame all 00ff00
step "per-key frame: only LED 0 WHITE (which key lights?)" frame 0 ffffff
step "per-key frame: only LED 5 WHITE (which key lights?)" frame 5 ffffff
# Profile LEDs by the thumb key: class 03 cmd 00 args [varstore, led, on/off], LEDs 0C/0D/0E.
for vs in 01 00; do
  "$B/razercmd" raw 1f 03 00 $vs 0d 01 >/dev/null; "$B/razercmd" raw 1f 03 00 $vs 0e 01 >/dev/null
  step "side LEDs (varstore $vs): ALL THREE ON" raw 1f 03 00 $vs 0c 01
  "$B/razercmd" raw 1f 03 00 $vs 0e 00 >/dev/null
  step "side LEDs (varstore $vs): only the FIRST (0C) on" raw 1f 03 00 $vs 0d 00
  step "side LEDs (varstore $vs): ALL OFF" raw 1f 03 00 $vs 0c 00
done
echo; echo "done"
