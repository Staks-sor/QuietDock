#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Нужен Mac с Apple Silicon и Xcode."; exit 1; }
export PATH="/opt/homebrew/bin:/opt/homebrew/opt/lld/bin:/opt/homebrew/opt/bison/bin:/opt/homebrew/opt/flex/bin:/opt/homebrew/opt/libtool/libexec/gnubin:$PATH"
if [[ -z ${DEVELOPER_DIR:-} && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
missing=""
for name in git xcodebuild xcodegen brew python3 docker cmake ninja gmake meson ld.lld pkg-config autoreconf bison flex rsync; do
    command -v "$name" >/dev/null || missing="$missing $name"
done
if [[ -n $missing ]]; then echo "Не хватает утилит:$missing. См. README.md"; exit 1; fi
xcrun --sdk iphoneos --show-sdk-version
endpoint=${DOCKER_HOST:-}
if [[ -z $endpoint || -n ${DOCKER_CONTEXT:-} ]]; then
    endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
fi
[[ $endpoint == unix://* ]] || { echo "Нужен локальный Docker."; exit 1; }
unset BUILDX_BUILDER
docker info >/dev/null
mkdir -p Build
if [[ ! -x Build/env/bin/python3 ]]; then python3 -m venv Build/env; fi
source Build/env/bin/activate
python3 -m pip install -q mako packaging pyyaml
python3 -m unittest discover -s tests
export UML_MESA_PYTHON="$PWD/Build/env/bin/python3"
bash scripts/image.sh
bash scripts/runtime.sh
xcodegen generate
xcodebuild -project QuietDock.xcodeproj -scheme QuietDock -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath Build/DerivedData CODE_SIGNING_ALLOWED=NO build
app=Build/DerivedData/Build/Products/Release-iphoneos/QuietDock.app
test -s "$app/server.erofs"
for name in KRuntime_6_18_4K KosmicKrisp MesaEGL MesaGallium; do
    test -x "$app/Frameworks/$name.framework/$name"
done
echo "Сборка без подписи проверена."
if [[ ${QD_SETUP:-0} != 1 ]]; then open QuietDock.xcodeproj; fi
