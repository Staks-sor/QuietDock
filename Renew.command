#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
umask 077
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$PATH"
mode=${1:---prepare}
[[ $mode == --prepare || $mode == --install || $mode == --nightly || $mode == --bootstrap ]] || exit 2
py=Build/env/bin/python3
if [[ $mode == --nightly ]]; then
    "$py" -m scripts.nightly due || { rc=$?; [[ $rc == 3 ]] && exit 0; exit "$rc"; }
fi
uid=$("$py" -c 'from scripts.device import device; print(device() or "")')
team=$("$py" -c 'from scripts.device import team; print(team() or "")')
[[ -n $uid && -n $team ]] || { echo "Проверьте iPhone 11 по USB и команду подписи Xcode."; exit 1; }
bundle=org.quietdock.personal.t$(echo "$team" | tr '[:upper:]' '[:lower:]')
dir=Build/Renew
app="$dir/Build/Products/Release-iphoneos/QuietDock.app"
mkdir -p "$dir"
if [[ $mode == --prepare || $mode == --nightly ]]; then
    xcodegen generate
    xcodebuild -project QuietDock.xcodeproj -scheme QuietDock -configuration Release \
        -destination "platform=iOS,id=$uid" -derivedDataPath "$dir" -allowProvisioningUpdates \
        DEVELOPMENT_TEAM="$team" PRODUCT_BUNDLE_IDENTIFIER="$bundle" CODE_SIGN_STYLE=Automatic build \
        > "$dir/build.log" 2>&1 || { echo "Ошибка подписи. Проверьте Build/Renew/build.log и учётную запись в Xcode."; exit 1; }
fi
codesign --verify --deep --strict "$app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bundle"
expiry() {
    security cms -D -i "$1/embedded.mobileprovision" | plutil -extract ExpirationDate raw -
}
until_date=$(expiry "$app")
echo "Срок подготовленной сборки до $until_date (UTC)."
state="$HOME/Library/Application Support/QuietDock"
installed=$(cat "$state/installed-expiry" 2>/dev/null || true)
if [[ -n $installed && ( $until_date < $installed || ( $until_date == $installed && $mode != --bootstrap ) ) ]]; then
    echo "Срок не увеличился. Установленная версия сохранена."
    exit 0
fi
if [[ $mode == --prepare ]]; then
    echo 'Для установки после остановки Linux с кодом 0 выполните ./Renew.command --install'
    exit 0
fi
[[ -n $installed ]] || { echo 'Нет даты установленного профиля. Проверьте текущую сборку в Xcode.'; exit 1; }
"$py" -c 'import datetime as d,sys; sys.exit(d.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")) <= d.datetime.now(d.timezone.utc))' "$until_date"
test "$uid" = "$("$py" -c 'from scripts.device import device;print(device() or "")')"
if [[ $mode == --nightly ]]; then
    [[ $(cat "$state/installed-expiry") == "$installed" ]] || exit 1
    notify_failure() {
        osascript -e 'display notification "Не удалось завершить обновление. Проверьте iPhone." with title "QuietDock"' || true
    }
    "$py" -m scripts.nightly request "$uid" "$bundle" "$installed"
    trap notify_failure ERR
else
"$py" - "$uid" "$bundle" <<'PY'
import subprocess, sys
from scripts.device import require_stopped
try:
    require_stopped(*sys.argv[1:])
except (OSError, ValueError, subprocess.SubprocessError) as err:
    sys.exit(str(err) if isinstance(err, ValueError) else "Не удалось проверить остановку Linux.")
PY
fi
xcrun devicectl device install app --device "$uid" "$app" >"$dir/install.log"
echo "$until_date" > "$state/installed-expiry.tmp"
mv "$state/installed-expiry.tmp" "$state/installed-expiry"
xcrun devicectl device process launch --device "$uid" "$bundle" >"$dir/launch.log"
if [[ $mode == --nightly ]]; then
    "$py" -m scripts.nightly verify "$uid" "$bundle"
fi
echo "Обновление установлено. Проверьте сервер."
