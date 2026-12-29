#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Test the guest's SSH entry point on Docker Desktop with disposable keys.
set -euo pipefail
unset DOCKER_CONTEXT
export DOCKER_HOST="unix://$HOME/.docker/run/docker.sock"
tmp=$(mktemp -d)
id=
cleanup() {
    if [[ -n $id ]]; then docker rm -f "$id" >/dev/null; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
ssh-keygen -q -t ed25519 -N '' -f "$tmp/client"
id=$(docker run -d --rm --read-only --tmpfs /run --tmpfs /data --tmpfs /tmp \
    --tmpfs /var/log -p 127.0.0.1::22 quietdock-guest:local sleep 90)
docker exec -i -w /opt/qd "$id" python3 -B -c \
    'import agent,sys; print(agent.start_ssh(sys.stdin.read()))' < "$tmp/client.pub"
port=$(docker port "$id" 22/tcp)
printf '[127.0.0.1]:%s ' "${port##*:}" >"$tmp/known_hosts"
docker exec "$id" cat /data/ssh/host_ed25519.pub >>"$tmp/known_hosts"
ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$tmp/known_hosts" \
    -i "$tmp/client" -p "${port##*:}" root@127.0.0.1 \
    'set -e; test "$(id -u)" = 0; dpkg --print-architecture; cat /etc/issue; dockerd --version; docker compose version'
