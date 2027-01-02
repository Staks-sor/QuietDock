#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# On an Apple Silicon Mac with Homebrew LLVM/lld and a local ARM64 Docker engine.
set -euo pipefail
cd "$(dirname "$0")/../.."
src="$PWD/benchmarks/http"
out="$PWD/Build/blood"
export PATH="$out/compiler:/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:$PATH"
export BLOOD_CPU=generic BLOOD_MUSL_SYSROOT="$out/musl" BLOOD_OFFLINE=1 XDG_CACHE_HOME="$out/cache"
mkdir -p "$out/musl"
blood --version
rustc -V
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ "$endpoint" == unix://* ]] || { echo "Use a local Docker engine." >&2; exit 1; }
image=rust:1.93-alpine
docker run --rm --network none --platform linux/arm64 "$image" sh -ec '
  tar cf - usr/include usr/lib/*.o usr/lib/*.a usr/lib/gcc/aarch64-alpine-linux-musl/*/libgcc*.a usr/lib/gcc/aarch64-alpine-linux-musl/*/crt*.o
' | tar xf - -C "$out/musl"
cp "$out"/musl/usr/lib/gcc/*/*/{crt*.o,libgcc*.a} "$out/musl/usr/lib/"
(
  cd "$src/blood"
  blood check
  blood build --release --opt 3 --lto full --target aarch64-unknown-linux-musl -o "$out/srv-blood"
)
rustc --edition 2021 --target aarch64-unknown-linux-musl -C target-cpu=generic \
    -C linker=/opt/homebrew/bin/ld.lld -C opt-level=3 -C panic=abort -C lto=fat \
    -C codegen-units=1 -C strip=symbols benchmarks/http/server.rs -o "$out/srv-rust"
docker run --rm --network none --platform linux/arm64 -i "$image" sh -ec '
    gcc -O3 -Wall -Wextra -Werror -pthread -static -s -x c - -o /tmp/load
    cat /tmp/load
' < "$src/load.c" > "$out/load"
chmod 755 "$out/load"
file "$out"/srv-{blood,rust} "$out/load"
wc -c "$out"/srv-{blood,rust}
