#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build
temp=$(mktemp -d "$PWD/Build/image.XXXXXX")
id=
cleanup() {
  if [[ -n $id ]]; then docker rm "$id" >/dev/null || true; fi
  rm -rf "$temp"
}
trap cleanup EXIT
docker build --platform linux/arm64 --target packer -t quietdock-packer:local guest
docker build --platform linux/arm64 -t quietdock-guest:local guest
id=$(docker create --platform linux/arm64 quietdock-guest:local /bin/true)
docker export "$id" | docker run --rm -i --platform linux/arm64 -v "$temp:/out" quietdock-packer:local bash -ec '
  mkdir /rootfs
  tar -xpf - --numeric-owner -C /rootfs
  cd /rootfs
  rm -f .dockerenv etc/resolv.conf etc/hosts
  echo quietdock >etc/hostname
  echo "nameserver 10.0.2.3" >etc/resolv.conf
  echo "127.0.0.1 localhost quietdock" >etc/hosts
  mkdir -p dev proc sys run tmp var/log
  test -x opt/qd/init
  test -s opt/qd/probe.tar
  test -s opt/qd/sshd_config
  test -x opt/qd/qd-agent
  test -x usr/sbin/sshd
  test -s etc/alpine-release
  test -x sbin/tini
  test -x usr/bin/dockerd
  test ! -e usr/bin/python3
  if compgen -G "etc/ssh/ssh_host_*" >/dev/null; then exit 1; fi
  mkfs.erofs --quiet -d1 -b4096 -zzstd,level=8 -C32768 /out/server.erofs .
  fsck.erofs --extract /out/server.erofs
'
mv "$temp/server.erofs" Build/server.erofs
