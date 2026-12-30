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

APP_VERSION="0.0.0"
if [[ -f "$ROOT_DIR/VERSION" ]]; then
    APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
    APP_VERSION="${APP_VERSION#v}"
fi

# Sync generated resources if shared/ changed (0ms no-op when untouched)
if command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/shared/gen-resources.py" ]]; then
    python3 "$ROOT_DIR/shared/gen-resources.py"
fi

# Stop ONLY previous dev instances launched from this workspace (never touches installed Release PinClip.app)
pkill -f "$MACOS_DIR/.build/.*/PinClip Debug.app/Contents/MacOS/PinClipDebug" 2>/dev/null || true
pkill -f "$MACOS_DIR/.build/.*/PinClip Debug.app/Contents/MacOS/PinClip-PackWorker" 2>/dev/null || true
pkill -f "$MACOS_DIR/.build/.*/PinClipMac" 2>/dev/null || true

if [[ "$SKIP_RUST" -eq 0 ]]; then
    echo "==> [1/3] Building pinclip-ffi, pinclip-recorder & pinclip-pack-worker ($CONFIGURATION, macOS >= $MACOSX_DEPLOYMENT_TARGET)..."
    if [[ "$CONFIGURATION" == "release" ]]; then
        cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker --release
    else
        cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker
    fi
    mkdir -p "$MACOS_DIR/Vendor"
    cp -f "$ROOT_DIR/target/$CONFIGURATION/libpinclip_ffi.a" "$VENDOR_LIB"
elif [[ ! -f "$VENDOR_LIB" ]]; then
    echo "Error: $VENDOR_LIB not found. Run once without --skip-rust first." >&2
    exit 1
fi

echo "==> [2/3] Building PinClipMac ($CONFIGURATION)..."
cd "$MACOS_DIR"
BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
BIN_PATH="$BIN_DIR/PinClipMac"
# SwiftPM does not track static libraries passed via unsafeFlags linkerSettings,
# so force a fast relink whenever Vendor/libpinclip_ffi.a is newer than the binary.
if [[ -f "$BIN_PATH" && "$VENDOR_LIB" -nt "$BIN_PATH" ]]; then
    echo "==> Detected updated libpinclip_ffi.a; forcing PinClipMac relink..."
    rm -f "$BIN_PATH"
fi
swift build -c "$CONFIGURATION"

LAUNCH_BIN="$BIN_PATH"
RECORDER_BIN="$ROOT_DIR/target/$CONFIGURATION/pinclip-recorder"
if [[ -f "$RECORDER_BIN" ]]; then
    cp -f "$RECORDER_BIN" "$BIN_DIR/pinclip-recorder"
    chmod +x "$BIN_DIR/pinclip-recorder"
fi
PACK_WORKER_BIN="$ROOT_DIR/target/$CONFIGURATION/PinClip-PackWorker"
if [[ -f "$PACK_WORKER_BIN" ]]; then
    cp -f "$PACK_WORKER_BIN" "$BIN_DIR/PinClip-PackWorker"
    chmod +x "$BIN_DIR/PinClip-PackWorker"
fi

# In Debug mode, wrap the executable in a lightweight .app bundle with its own
# CFBundleIdentifier (`com.pinclip.app.debug`) so macOS TCC permissions, data dir,
# single-instance lock, and global hotkeys stay completely isolated from Release PinClip.app.
if [[ "$CONFIGURATION" == "debug" ]]; then
    DEBUG_APP="$BIN_DIR/PinClip Debug.app"
    mkdir -p "$DEBUG_APP/Contents/MacOS" "$DEBUG_APP/Contents/Resources"
    cp -f "$BIN_PATH" "$DEBUG_APP/Contents/MacOS/PinClipDebug"
    chmod +x "$DEBUG_APP/Contents/MacOS/PinClipDebug"
    if [[ -f "$RECORDER_BIN" ]]; then
        cp -f "$RECORDER_BIN" "$DEBUG_APP/Contents/MacOS/pinclip-recorder"
        chmod +x "$DEBUG_APP/Contents/MacOS/pinclip-recorder"
    fi
    if [[ -f "$PACK_WORKER_BIN" ]]; then
        cp -f "$PACK_WORKER_BIN" "$DEBUG_APP/Contents/MacOS/PinClip-PackWorker"
        chmod +x "$DEBUG_APP/Contents/MacOS/PinClip-PackWorker"
    fi

    ICON_SRC="$ROOT_DIR/shared/icons/app/icon.icns"
    if [[ -f "$ICON_SRC" && ! -f "$DEBUG_APP/Contents/Resources/AppIcon.icns" ]]; then
        cp -f "$ICON_SRC" "$DEBUG_APP/Contents/Resources/AppIcon.icns"
    fi

    cat > "$DEBUG_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>PinClip Debug</string>
    <key>CFBundleExecutable</key>
    <string>PinClipDebug</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.pinclip.app.debug</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PinClip Debug</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MACOSX_DEPLOYMENT_TARGET}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>PinClip Debug 需要录屏权限以进行截图、标注、贴图和本地 OCR 识别。</string>
</dict>
</plist>
EOF

    if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
        if security find-identity -p codesigning 2>/dev/null | grep -Fq '"PinClip Self-Signed"'; then
            CODESIGN_IDENTITY="PinClip Self-Signed"
        else
            CODESIGN_IDENTITY="-"
        fi
    fi
    codesign --force --deep --sign "$CODESIGN_IDENTITY" "$DEBUG_APP" >/dev/null 2>&1 || true
    LAUNCH_BIN="$DEBUG_APP/Contents/MacOS/PinClipDebug"
fi

if [[ "$BUILD_ONLY" -eq 1 ]]; then
    echo "==> Build complete: $LAUNCH_BIN"
    exit 0
fi

echo "==> [3/3] Launching $LAUNCH_BIN"
export RUST_BACKTRACE=1
exec "$LAUNCH_BIN"
