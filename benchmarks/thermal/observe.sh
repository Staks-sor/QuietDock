#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
cd /tmp/qd-thermal
./srv-rust &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
trap 'exit 1' HUP TERM INT
sleep 0.3
kill -0 "$pid"
sample() {
    start=$(./marker)
    load=$(./load-ms 8 "$2")
    set -- "$1" $start $load
    echo "$@"
}
for i in $(seq 1 4); do sample idle 150; sleep 1; done
low=0
for i in $(seq 1 135); do
    test ! -f stop || break
    row=$(sample load 2000)
    echo "$row"
    rate=$(echo "$row" | awk '{print int($11)}')
    if test "$rate" -lt 13500; then low=$((low+1)); else low=0; fi
    if test "$low" -ge 2; then break; fi
done
for i in $(seq 1 35); do
    test ! -f stop || break
    sleep 3
    sample cool 150
done
