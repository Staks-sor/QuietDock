#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$PATH"
cd "$(dirname "$0")/.."
dest=${1:-Build}
mkdir -p "$dest"
if ! command -v rustc >/dev/null || ! compgen -G "$(rustc --target aarch64-apple-ios --print target-libdir)/libstd-*.rlib" >/dev/null; then
    echo "Установите Rust через rustup и выполните rustup target add aarch64-apple-ios." >&2
    exit 1
fi
SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path) IPHONEOS_DEPLOYMENT_TARGET=26.0 \
    rustc --edition 2021 --target aarch64-apple-ios --crate-type staticlib \
    -C opt-level=s -C panic=abort -C lto=thin native/queue.rs -o "$dest/libquietnative.a"
