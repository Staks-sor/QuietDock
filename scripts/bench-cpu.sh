#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Run inside Alpine. Four equal workers, checked digest, time from guest uptime.
set -eu
grep -c ^processor /proc/cpuinfo
free -k
for n in 1 2 3; do
 start=$(cut -d' ' -f1 /proc/uptime)
 pids=""
 for i in 1 2 3 4; do
   ( dd if=/dev/zero bs=1M count=32 2>/dev/null | sha256sum |grep -q '^83ee47245398adee79bd9c0a8bc57b821e92aba10f5f9ade8a5d1fae4d8c4302 ' ) &
   pids="$pids $!"
 done
 for pid in $pids; do wait "$pid";done
 awk -v t="$start" '{print "128 MiB verified in", $1-t, "s"}' /proc/uptime
 sleep 1
done
free -k
