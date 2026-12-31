#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
    echo "Нужен Mac с Apple Silicon. Запустите Терминал без Rosetta."
    exit 1
fi
if [[ $EUID -eq 0 ]]; then echo "Запустите без sudo."; exit 1; fi
mkdir -p Build
umask 022
log=$(mktemp "$PWD/Build/setup.XXXXXX")
echo "Локальный журнал $log"
exec > >(tee -a "$log") 2>&1
stage="проверка Xcode"
trap 'echo "Прерван этап «${stage}». Журнал $log"' ERR
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/opt/lld/bin:/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/opt/libtool/libexec/gnubin:$PATH"
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    else
        echo "Установите Xcode из App Store, откройте его и повторите запуск."
        open 'macappstore://apps.apple.com/app/id497799835'
        exit 1
    fi
fi
if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || ! xcrun --sdk iphoneos --show-sdk-version; then
    echo "Завершите первый запуск Xcode и установите поддержку iOS. Затем повторите запуск."
    open -a Xcode
    exit 1
fi
xcodebuild -version
df -h .
if ! command -v brew >/dev/null; then
    echo "Установите Homebrew с официальной страницы и запустите снова."
    open https://brew.sh
    exit 1
fi
stage="зависимости Homebrew"
export HOMEBREW_NO_INSTALL_UPGRADE=1
need() {
    local f
    local packages=()
    for f in "$@"; do
        if ! brew list --formula --versions "$f" 2>/dev/null | grep -q .; then
            packages+=("$f")
        fi
    done
    if [[ ${#packages[@]} -gt 0 ]]; then
        echo "Ставлю через Homebrew: ${packages[*]}"
        brew install --formula "${packages[@]}"
    fi
}
need xcodegen cmake ninja make llvm lld meson pkgconf autoconf automake libtool bison flex rsync python
export PATH="$(brew --prefix python)/libexec/bin:$PATH"
stage="Rust для iPhone"
if ! command -v rustup >/dev/null; then need rustup; fi
if ! rustup show active-toolchain >/dev/null 2>&1; then
    rustup toolchain install stable --profile minimal
fi
rustup target add aarch64-apple-ios
stage="Docker для сборки Linux"
# Only build on a local Docker daemon. Do not select or modify remote hosts.
local_engine() {
    command -v docker >/dev/null || return 1
    local endpoint
    if [[ -n ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} ]]; then
        endpoint=$DOCKER_HOST
    else
        endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || return 1
    fi
    [[ "$endpoint" == unix://* ]] && docker info >/dev/null 2>&1
}
if ! local_engine && [[ -d /Applications/Docker.app ]]; then
    open -a Docker
    for i in {1..45}; do if local_engine; then break; fi; sleep 2; done
fi
stop_vm=0
cleanup() {
    if [[ $stop_vm == 1 ]]; then
        (unset DOCKER_HOST DOCKER_CONFIG DOCKER_CONTEXT; colima stop quietdock-build) || true
    fi
}
trap cleanup EXIT
if ! local_engine; then
    command -v docker >/dev/null || need docker
    need colima docker-buildx
    unset DOCKER_CONTEXT DOCKER_HOST
    if ! colima status quietdock-build >/dev/null 2>&1; then
        colima start quietdock-build --activate=false --cpu 2 --memory 4 --disk 24
        stop_vm=1
    fi
    export DOCKER_HOST="unix://$HOME/.colima/quietdock-build/docker.sock"
    export DOCKER_CONFIG="$PWD/Build/docker-local"
    mkdir -p "$DOCKER_CONFIG/cli-plugins"
    ln -sf "$(brew --prefix docker-buildx)/bin/docker-buildx" "$DOCKER_CONFIG/cli-plugins/docker-buildx"
    local_engine
fi
stage="Linux, Kernarium и сборка для iOS"
export QD_SETUP=1
bash build.command
stage="проверка подписи и подключённого iPhone 11"
Build/env/bin/python3 scripts/device.py
stage="срок профиля"
state="$HOME/Library/Application Support/QuietDock"
mkdir -p -m 700 "$state"
profile=Build/Signed/Build/Products/Release-iphoneos/QuietDock.app/embedded.mobileprovision
expiry=$(security cms -D -i "$profile" | plutil -extract ExpirationDate raw -)
echo "$expiry" > "$state/installed-expiry"
echo "Профиль до $expiry (UTC). Для проверки продления используйте Renew.command."
