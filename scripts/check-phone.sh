#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Run in the Alpine guest. Publish on loopback only, never touch business data.
set -eu
test "$(hostname)" = quietdock
test -r /opt/qd/compose.yaml
file=$(mktemp)
project="qdcheck$(date +%s)$$"
compose() { docker compose -p "$project" -f "$file" "$@"; }
cleanup() {
    compose down -v --timeout 1 || echo "Проверьте временный проект $project" >&2
    rm -f "$file"
}
sed -e 's/"8080:8080"/"127.0.0.1::8080"/' -e 's/unless-stopped/"no"/' /opt/qd/compose.yaml >"$file"
grep -q '127.0.0.1::8080' "$file"
trap cleanup EXIT
before=
for pass in 1 2; do
    compose up -d --force-recreate --timeout 1
    address=$(compose port probe 8080)
    case "$address" in 127.0.0.1:*) ;; *) exit 1 ;; esac
    result=$(curl --noproxy '*' -fsS --max-time 5 --retry 4 --retry-connrefused "http://$address/")
    echo "$result" | grep -Eq '^QuietDock OK [a-f0-9]{32}$'
    if [ -n "$before" ]; then test "$before" = "$result"; fi
    before=$result
done
echo "Docker bridge, published port and persistent volume OK"
