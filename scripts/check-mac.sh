#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
url=${1:?Передайте адрес из QuietDock, например http://192.168.1.20:8080}
n=${2:-60}
previous=""
failed=0
for ((i=1;i<=n;i++)); do
    result=$(curl --noproxy '*' -fsS --max-time 5 "$url/" || true)
    if [[ ! $result =~ ^QuietDock\ OK\ [a-f0-9]{32}$ ]]; then
        echo "$(date +%T) Нет ожидаемого ответа"; failed=$((failed+1))
    else
        if [[ -n $previous && $previous != "$result" ]]; then echo "ID тома изменился"; exit 2; fi
        previous=$result
        echo "$(date +%T) $result"
    fi
    if ((i<n)); then sleep 60; fi
done
echo "Ошибок $failed из $n"
test "$failed" = 0
