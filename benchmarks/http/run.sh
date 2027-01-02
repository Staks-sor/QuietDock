#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")/../.."
case ${1:-primary} in
    primary) order="rust blood blood rust blood rust rust blood"; duration=10; pause=8 ;;
    control) order="blood rust rust blood rust blood blood rust"; duration=5; pause=0 ;;
    *) exit 2 ;;
esac
work="$PWD/Build/blood"
src="$PWD/benchmarks/http"
out=$(mktemp -d "$work/trial.XXXXXX")
echo "Results in $out"
cp "$work"/srv-{blood,rust} "$work/load" "$src/round.sh" "$out/"
chmod 755 "$out"/srv-* "$out/load" "$out/round.sh"
Build/env/bin/python3 -c 'from scripts.device import device; import sys; sys.exit(0 if device() else 1)'
guest() {
    Build/env/bin/python3 -c '
from scripts.maintenance import ssh, GUARD
import sys
ssh(GUARD+sys.argv[1], source=sys.stdin.buffer, output=sys.stdout.buffer, timeout=65)
' "$1"
}
"$work/thermenv/bin/python" "$src/temperature.py" > "$out/battery.tsv" &
sensor=$!
cleanup() {
    kill "$sensor" 2>/dev/null || true
    if [[ ${created:-} == yes ]]; then
        guest 'cd /tmp/qd-http-trial && rm -f srv-blood srv-rust load round.sh && rmdir /tmp/qd-http-trial' </dev/null
    fi
}
trap cleanup EXIT
guest 'mkdir -m 755 /tmp/qd-http-trial' </dev/null
created=yes
COPYFILE_DISABLE=1 tar -C "$out" -cf - srv-blood srv-rust load round.sh | guest 'cd /tmp/qd-http-trial && tar xf -'
sleep 3
for lang in $order; do
    awk -v t="$(date +%s)" 'END {if(t-$1>12 || $2>36 || $2<10) exit 1}' "$out/battery.tsv" ||
        { echo "Missing or out-of-range temperature"; exit 1; }
    echo "$lang $(date +%T)"
    guest "cd /tmp/qd-http-trial && timeout 55 su -s /bin/sh nobody -c './round.sh $lang $duration'" </dev/null >>"$out/results.tsv"
    sleep "$pause"
done
Build/env/bin/python3 "$src/compare.py" "$out" "$out/summary.csv" "${1:-primary}"
