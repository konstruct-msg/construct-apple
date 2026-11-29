#!/bin/bash
# trials.sh K ARGS... — run `build/churn ARGS...` K times; the defaults are put back after every run,
# crashed or not. Prints one line per run: its exit (139 = SIGSEGV) and churn's last line.
cd "$(dirname "$0")/build"
k=$1; shift
read -r _ IN OUT < <(./churn devices | grep '^defaults')
echo "saved defaults in=$IN out=$OUT; churn $*"
crashes=0
for i in $(seq 1 "$k"); do
    out=$(./churn "$@" 2>&1); rc=$?
    echo "$out" > "run-$(echo "$*" | tr ' ' _)-$i.log"
    ./churn restore "$IN" "$OUT" >/dev/null
    [ $rc -ne 0 ] && crashes=$((crashes + 1))
    echo "run $i rc=$rc | $(echo "$out" | tail -1)"
    sleep 3
done
./churn restore "$IN" "$OUT"
echo "crashes $crashes/$k"
