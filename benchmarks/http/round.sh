#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
cd /tmp/qd-http-trial
case "$1" in blood|rust) server=./srv-$1 ;; *) exit 2 ;; esac
sample() {
    awk '/^(Rss|Pss|Private_Dirty|Private_Clean):/ {printf "%s %s ",$1,$2} END {print ""}' /proc/$pid/smaps_rollup
    awk '/^(VmHWM|VmRSS|RssAnon|Threads):/ {printf "%s %s ",$1,$2} END {print ""}' /proc/$pid/status
    awk '{print "cpu-ticks",$14+$15}' /proc/$pid/stat
}
"$server" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
trap 'exit 1' HUP TERM INT
sleep 0.3
kill -0 "$pid"
echo begin "$1" "$(date +%s)"
sample
./load 2 2
for clients in 1 8; do
    echo start "$clients" "$(date +%s)"
    sample
    ./load "$clients" "$2" &
    child=$!
    sleep 1
    sample
    wait "$child"
    sample
    echo end "$clients" "$(date +%s)"
done
