#!/bin/sh
# Probe for the three side (profile) LEDs. Run via: make -C driver sideled
B="$(cd "$(dirname "$0")/../build" && pwd)"
n=0
step() { n=$((n+1)); echo; echo "=== $n: $1"; shift; out=$("$B/razercmd" "$@"); echo "$out" | sed 's/^/    /'
  case "$out" in *"status=ok"*) sleep 5 ;; *) sleep 0.3 ;; esac; }
step "frame: only LED 20 (unmapped) WHITE, rest off" frame 20 ffffff
step "frame: everything off (baseline)" frame none 000000
for txn in 3f ff 1f; do
  step "profile LED 0C on, class 03 txn $txn" raw $txn 03 00 01 0c 01
done
for led in 0c 0d 0e 0a 01 02 03; do
  step "extended static WHITE on LED $led" raw 1f 0f 02 01 $led 01 00 00 01 ff ff ff
done
for led in 0c 0d 0e; do
  step "extended brightness 255 on LED $led" raw 1f 0f 04 01 $led ff
done
echo; echo "done"
