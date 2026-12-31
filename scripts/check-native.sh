#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
rustc --edition 2021 --test native/queue.rs -o "$tmp/queue"
"$tmp/queue"
xcrun swiftc App/InvoiceReview.swift tests/invoice-review.swift -o "$tmp/review"
"$tmp/review"
xcrun swiftc App/Renewal.swift tests/renewal-window.swift -o "$tmp/renewal"
"$tmp/renewal"
