#!/usr/bin/env bash
set -euo pipefail

# Ensure Cargo / Homebrew are on PATH even when launched from GUI IDEs (e.g. IntelliJ IDEA)
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"

CONFIGURATION="debug"
SKIP_RUST=0
BUILD_ONLY=0

for arg in "$@"; do
    case "$arg" in
        --release) CONFIGURATION="release" ;;
        --skip-rust) SKIP_RUST=1 ;;
        --build-only) BUILD_ONLY=1 ;;
        -h|--help)
            echo "Usage: $0 [--release] [--skip-rust] [--build-only]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS_DIR="$ROOT_DIR/apps/macos"
VENDOR_LIB="$MACOS_DIR/Vendor/libpinclip_ffi.a"

# Sync generated resources if shared/ changed (0ms no-op when untouched)
if command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/shared/gen-resources.py" ]]; then
    python3 "$ROOT_DIR/shared/gen-resources.py"
fi

# Stop any previous dev instance launched from this workspace
pkill -f "$MACOS_DIR/.build/.*/PinClipMac" 2>/dev/null || true

if [[ "$SKIP_RUST" -eq 0 ]]; then
    echo "==> [1/3] Building pinclip-ffi staticlib ($CONFIGURATION, macOS >= $MACOSX_DEPLOYMENT_TARGET)..."
    if [[ "$CONFIGURATION" == "release" ]]; then
        cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi --release
    else
        cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi
    fi
    mkdir -p "$MACOS_DIR/Vendor"
    cp -f "$ROOT_DIR/target/$CONFIGURATION/libpinclip_ffi.a" "$VENDOR_LIB"
elif [[ ! -f "$VENDOR_LIB" ]]; then
    echo "Error: $VENDOR_LIB not found. Run once without --skip-rust first." >&2
    exit 1
fi

echo "==> [2/3] Building PinClipMac ($CONFIGURATION)..."
cd "$MACOS_DIR"
BIN_PATH="$(swift build -c "$CONFIGURATION" --show-bin-path)/PinClipMac"
# SwiftPM does not track static libraries passed via unsafeFlags linkerSettings,
# so force a fast relink whenever Vendor/libpinclip_ffi.a is newer than the binary.
if [[ -f "$BIN_PATH" && "$VENDOR_LIB" -nt "$BIN_PATH" ]]; then
    echo "==> Detected updated libpinclip_ffi.a; forcing PinClipMac relink..."
    rm -f "$BIN_PATH"
fi
swift build -c "$CONFIGURATION"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
    echo "==> Build complete: $BIN_PATH"
    exit 0
fi

echo "==> [3/3] Launching $BIN_PATH"
export RUST_BACKTRACE=1
exec "$BIN_PATH"
