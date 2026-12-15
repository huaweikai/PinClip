#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
echo "==> Building pinclip-ffi (Rust staticlib)..."
cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi --release

echo "==> Building PinClipMac (SwiftUI + AppKit)..."
cd "$ROOT_DIR/apps/macos"
swift build -c release

echo "==> Done! Run with:"
echo "    $ROOT_DIR/apps/macos/.build/release/PinClipMac"
