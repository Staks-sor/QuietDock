#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Send a single image over the same pinned SSH connection as SSH.command.
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
file=${1:-"$root/examples/invoice.png"}
if [[ ! -s $file || ! -f $file ]] || (( $(stat -f %z "$file") > 8388608 )); then
    echo "Укажите непустой PNG или JPEG размером до 8 МиБ." >&2
    exit 1
fi
exec 3<"$file"
cd "$root"
ip=${2:-$(cat Build/iphone-ip)}
if [[ ! $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || ! -s Build/quietdock.known_hosts ]]; then
    echo "Сначала подключитесь через SSH.command и сверьте отпечаток с QuietDock." >&2
    exit 1
fi
display_result() {
    if [[ -t 1 ]]; then
        Build/env/bin/python3 -c 'import json,sys
data=sys.stdin.buffer.read()
if data:
    result=json.loads(data)
    if result.get("recovered_rows"):
        print("Перепроверено строк по снимку:",len(result["recovered_rows"]),file=sys.stderr)
    if result.get("incomplete_rows"):
        print("⚠ Проверьте неполные строки:",len(result["incomplete_rows"]),file=sys.stderr)
    print(result["text"] if result.get("ok") else result["error"])'
    else
        cat
        printf '\n'
    fi
}
/usr/bin/ssh -F /dev/null -T -p 2225 -i "$HOME/.ssh/iphone11" \
    -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o ConnectTimeout=10 \
    -o HostKeyAlias=quietdock-iphone11 -o UserKnownHostsFile=Build/quietdock.known_hosts \
    -o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no "root@$ip" \
    'curl --noproxy "*" -sS --max-time 80 --fail-with-body --data-binary @- http://127.0.0.1:8800/ocr' <&3 | display_result
