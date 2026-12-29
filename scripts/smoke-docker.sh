#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Optional Docker Desktop smoke test. Uses an isolated tag, project and volume.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
project="qdcheck$(date +%s)$$"
tag="quietdock-test:$project"
compose() { docker compose -p "$project" -f "$tmp/check.yaml" "$@"; }
cleanup() {
  if [[ -f $tmp/check.yaml ]]; then compose down -v || true; fi
  docker image rm "$tag" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
docker run --rm --platform linux/arm64 quietdock-guest:local cat /opt/qd/probe.tar |
  docker import --platform linux/arm64 - "$tag"
sed -e "s|quietdock/probe:1|$tag|" -e 's|"8080:8080"|"127.0.0.1::8080"|' guest/compose.yaml > "$tmp/check.yaml"
before=
for pass in 1 2; do
  compose up --force-recreate -d
  address=$(compose port probe 8080)
  result=$(curl --noproxy '*' -fsS --max-time 5 --retry 5 --retry-connrefused "http://$address/")
  [[ $result =~ ^QuietDock\ OK\ [a-f0-9]{32}$ ]]
  if [[ -n $before ]]; then test "$before" = "$result"; fi
  before=$result
  echo "$result"
done
