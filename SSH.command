#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
cd "$(dirname "$0")"
umask 077
echo "QuietDock · Ubuntu на iPhone 11"
echo "Дождитесь надписи «SSH включён». Если автозапуск SSH выключен, выберите «SSH 2225» до старта Ubuntu и нажмите «Включить SSH по ключу» после загрузки."
ip=${1:-}
if [[ -z $ip && -f Build/iphone-ip ]]; then
    ip=$(cat Build/iphone-ip)
fi
if [[ -z $ip ]]; then
    echo "Пароль Ubuntu не нужен. Скопируйте только цифры и точки после root@ с экрана QuietDock."
    read -r -p "IP-адрес iPhone: " ip
fi
octet='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
if [[ ! $ip =~ ^($octet\.){3}$octet$ ]]; then
    echo "Укажите IPv4 с экрана QuietDock." >&2
    exit 1
fi
echo "Подключение к $ip на порту 2225. При первом входе сверьте SHA256 с экраном QuietDock."
/usr/bin/ssh -F /dev/null -p 2225 -i "$HOME/.ssh/iphone11" \
    -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o ConnectTimeout=10 \
    -o HostKeyAlias=quietdock-iphone11 -o UserKnownHostsFile=Build/quietdock.known_hosts \
    -o StrictHostKeyChecking=ask -o UpdateHostKeys=no "root@$ip" || {
    status=$?
    if [[ $status == 255 ]]; then
        echo "Проверьте адрес и надпись «SSH включён» в QuietDock. При несовпадении отпечатка остановитесь." >&2
    fi
    exit "$status"
}
