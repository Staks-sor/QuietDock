#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
cd /tmp/qd-sustain
./srv-rust &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
trap 'exit 1' HUP TERM INT
sleep 0.3
kill -0 "$pid"
sample() {
    read -r quota period </sys/fs/cgroup/quietdock/cpu.max
    start=$(./marker)
    load=$(./load-ms 8 "$2")
    set -- "$1" $start $load
    echo "$@" "$quota" "$period"
}
grep -q '^0::/quietdock/ssh$' /proc/self/cgroup
for i in $(seq 1 4); do sample idle 150; sleep 1; done
for i in $(seq 1 360); do
    test ! -f stop || break
    sample load 2000
done
