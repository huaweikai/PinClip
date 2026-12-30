#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
MODE="universal" # universal | host
LITE_MODE=0
CREATE_DMG=0
if [[ -z "${APP_VERSION:-}" ]]; then
    if [[ ! -f "$ROOT_DIR/VERSION" ]]; then
        echo "Error: missing $ROOT_DIR/VERSION" >&2
        exit 1
    fi
    APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
fi
APP_VERSION="${APP_VERSION#v}"
if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
    if security find-identity -p codesigning 2>/dev/null | grep -Fq '"PinClip Self-Signed"'; then
        CODESIGN_IDENTITY="PinClip Self-Signed"
    else
        CODESIGN_IDENTITY="-"
    fi
fi

for arg in "$@"; do
    case "$arg" in
        --universal) MODE="universal" ;;
        --host) MODE="host" ;;
        --lite) LITE_MODE=1 ;;
        --dmg) CREATE_DMG=1 ;;
        -h|--help)
            echo "Usage: $0 [--universal | --host] [--lite] [--dmg]"
            echo "  --universal  Build Universal Binary (arm64 + x86_64) [default]"
            echo "  --host       Build for current host architecture only"
            echo "  --lite       Skip bundled capability packs (privacy-ner & ocr-ppocr) for a ~15 MB .app"
            echo "  --dmg        Also create a compressed .dmg image"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

MACOS_DIR="$ROOT_DIR/apps/macos"
VENDOR_DIR="$MACOS_DIR/Vendor"
VENDOR_LIB="$VENDOR_DIR/libpinclip_ffi.a"
DIST_DIR="$MACOS_DIR/dist"
APP_BUNDLE="$DIST_DIR/PinClip.app"
PRIVACY_PACK_OUT="$ROOT_DIR/target/privacy-pack/privacy-ner-macos-universal"
PRIVACY_PACK_ZIP="$DIST_DIR/pinclip-privacy-ner-${APP_VERSION}-macos-universal.zip"
OCR_PACK_OUT="$ROOT_DIR/target/privacy-pack/ocr-ppocr-macos-universal"
OCR_PACK_ZIP="$DIST_DIR/pinclip-ocr-ppocr-${APP_VERSION}-macos-universal.zip"
RECORDER_HELPER="$ROOT_DIR/target/release/pinclip-recorder-universal"
PACK_WORKER_HELPER="$ROOT_DIR/target/release/PinClip-PackWorker-universal"

mkdir -p "$VENDOR_DIR" "$DIST_DIR"

if [[ "$LITE_MODE" -eq 0 ]]; then
    if ! command -v python3 >/dev/null 2>&1; then
        echo "Error: python3 is required to build capability packs (pass --lite to skip)" >&2
        exit 1
    fi
    echo "==> Preparing capability packs (privacy-ner & ocr-ppocr, macos-universal)..."
    python3 "$ROOT_DIR/scripts/prepare_privacy_pack.py" \
        --platform macos-universal \
        --out "$PRIVACY_PACK_OUT" \
        --zip "$PRIVACY_PACK_ZIP" \
        --cache "$ROOT_DIR/target/privacy-pack/cache"
    python3 "$ROOT_DIR/scripts/prepare_ocr_pack.py" \
        --platform macos-universal \
        --out "$OCR_PACK_OUT" \
        --zip "$OCR_PACK_ZIP" \
        --cache "$ROOT_DIR/target/privacy-pack/cache"
else
    echo "==> Skipping bundled capability packs (--lite mode)..."
fi

if command -v python3 >/dev/null 2>&1 && [[ -f "$ROOT_DIR/shared/gen-resources.py" ]]; then
    python3 "$ROOT_DIR/shared/gen-resources.py"
fi

if [[ "$MODE" == "universal" ]]; then
    INSTALLED_TARGETS="$(rustup target list --installed)"
    MISSING=()
    for t in aarch64-apple-darwin x86_64-apple-darwin; do
        if ! grep -qx "$t" <<< "$INSTALLED_TARGETS"; then
            MISSING+=("$t")
        fi
    done
    if [[ ${#MISSING[@]} -gt 0 ]]; then
        echo "Missing Rust targets for Universal build: ${MISSING[*]}" >&2
        echo "Install them with:" >&2
        echo "    rustup target add ${MISSING[*]}" >&2
        exit 1
    fi

    echo "==> [1/4] Building pinclip-ffi, pinclip-recorder & pinclip-pack-worker (arm64 + x86_64, macOS >= $MACOSX_DEPLOYMENT_TARGET)..."
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker --release --target aarch64-apple-darwin
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker --release --target x86_64-apple-darwin

    echo "==> [2/4] Creating universal binaries via lipo..."
    lipo -create \
        "$ROOT_DIR/target/aarch64-apple-darwin/release/libpinclip_ffi.a" \
        "$ROOT_DIR/target/x86_64-apple-darwin/release/libpinclip_ffi.a" \
        -output "$VENDOR_LIB"
    lipo -info "$VENDOR_LIB"

    mkdir -p "$(dirname "$RECORDER_HELPER")"
    lipo -create \
        "$ROOT_DIR/target/aarch64-apple-darwin/release/pinclip-recorder" \
        "$ROOT_DIR/target/x86_64-apple-darwin/release/pinclip-recorder" \
        -output "$RECORDER_HELPER"
    lipo -info "$RECORDER_HELPER"

    lipo -create \
        "$ROOT_DIR/target/aarch64-apple-darwin/release/PinClip-PackWorker" \
        "$ROOT_DIR/target/x86_64-apple-darwin/release/PinClip-PackWorker" \
        -output "$PACK_WORKER_HELPER"
    lipo -info "$PACK_WORKER_HELPER"

    echo "==> [3/4] Building PinClipMac (Swift Universal: arm64 + x86_64)..."
    cd "$MACOS_DIR"
    BUILT_BIN="$MACOS_DIR/.build/apple/Products/Release/PinClipMac"
    # SwiftPM does not track static libraries passed via unsafeFlags linkerSettings,
    # so force a relink whenever Vendor/libpinclip_ffi.a is newer than existing binaries.
    for candidate in \
        "$BUILT_BIN" \
        "$MACOS_DIR/.build/arm64-apple-macosx/release/PinClipMac" \
        "$MACOS_DIR/.build/x86_64-apple-macosx/release/PinClipMac"; do
        if [[ -f "$candidate" && "$VENDOR_LIB" -nt "$candidate" ]]; then
            rm -f "$candidate"
        fi
    done
    swift build -c release --arch arm64 --arch x86_64
else
    HOST_ARCH="$(uname -m)"
    echo "==> [1/4] Building pinclip-ffi, pinclip-recorder & pinclip-pack-worker ($HOST_ARCH, macOS >= $MACOSX_DEPLOYMENT_TARGET)..."
    cargo build --manifest-path "$ROOT_DIR/Cargo.toml" -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker --release
    cp -f "$ROOT_DIR/target/release/libpinclip_ffi.a" "$VENDOR_LIB"
    RECORDER_HELPER="$ROOT_DIR/target/release/pinclip-recorder"
    PACK_WORKER_HELPER="$ROOT_DIR/target/release/PinClip-PackWorker"

    echo "==> [2/4] Skipping lipo (--host mode)..."
    echo "==> [3/4] Building PinClipMac ($HOST_ARCH release)..."
    cd "$MACOS_DIR"
    BUILT_BIN="$(swift build -c release --show-bin-path)/PinClipMac"
    if [[ -f "$BUILT_BIN" && "$VENDOR_LIB" -nt "$BUILT_BIN" ]]; then
        rm -f "$BUILT_BIN"
    fi
    swift build -c release
fi

if [[ ! -f "$BUILT_BIN" ]]; then
    echo "Error: expected built executable at $BUILT_BIN" >&2
    exit 1
fi

echo "==> [4/4] Assembling PinClip.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

if [[ "$LITE_MODE" -eq 0 ]]; then
    mkdir -p "$APP_BUNDLE/Contents/Resources/Packs"
    cp -R "$PRIVACY_PACK_OUT" "$APP_BUNDLE/Contents/Resources/Packs/privacy-ner"
    cp -R "$OCR_PACK_OUT" "$APP_BUNDLE/Contents/Resources/Packs/ocr-ppocr"
fi

cp "$BUILT_BIN" "$APP_BUNDLE/Contents/MacOS/PinClip"
chmod +x "$APP_BUNDLE/Contents/MacOS/PinClip"
strip -x "$APP_BUNDLE/Contents/MacOS/PinClip" 2>/dev/null || true

cp "$RECORDER_HELPER" "$APP_BUNDLE/Contents/MacOS/pinclip-recorder"
chmod +x "$APP_BUNDLE/Contents/MacOS/pinclip-recorder"
strip -x "$APP_BUNDLE/Contents/MacOS/pinclip-recorder" 2>/dev/null || true

cp "$PACK_WORKER_HELPER" "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker"
chmod +x "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker"
strip -x "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker" 2>/dev/null || true

ICON_SRC="$ROOT_DIR/shared/icons/app/icon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>PinClip</string>
    <key>CFBundleExecutable</key>
    <string>PinClip</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.pinclip.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PinClip</string>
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
    <string>PinClip 需要录屏权限以进行截图、标注、贴图和本地 OCR 识别。</string>
</dict>
</plist>
EOF

echo "==> Signing PinClip.app with identity: $CODESIGN_IDENTITY"
if [[ "$LITE_MODE" -eq 0 ]]; then
    for PACK_DIR in "$APP_BUNDLE/Contents/Resources/Packs"/*; do
        [[ -d "$PACK_DIR" ]] || continue
        PACK_DYLIB="$PACK_DIR/lib/libonnxruntime.dylib"
        if [[ -f "$PACK_DYLIB" ]]; then
            codesign --force --sign "$CODESIGN_IDENTITY" "$PACK_DYLIB"
            # Signing rewrites Mach-O LC_CODE_SIGNATURE and changes dylib size/sha256;
            # refresh manifest.json BEFORE sealing the outer app bundle (without --deep).
            python3 "$ROOT_DIR/scripts/prepare_privacy_pack.py" --refresh-manifest "$PACK_DIR"
        fi
    done
fi
codesign --force --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/pinclip-recorder"
codesign --force --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker"
codesign --force --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
if [[ "$LITE_MODE" -eq 0 ]]; then
    for PACK_DIR in "$APP_BUNDLE/Contents/Resources/Packs"/*; do
        [[ -d "$PACK_DIR" ]] || continue
        python3 "$ROOT_DIR/scripts/prepare_privacy_pack.py" --verify-manifest "$PACK_DIR"
    done
fi

echo ""
echo "==> Verification:"
lipo -info "$APP_BUNDLE/Contents/MacOS/PinClip"
lipo -info "$APP_BUNDLE/Contents/MacOS/pinclip-recorder"
lipo -info "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker"
echo "==> Code signature designated requirement:"
codesign -d -r - "$APP_BUNDLE" 2>&1 || true
echo "==> Linked dynamic libraries (should only be /System or /usr/lib):"
for BIN_CHECK in "$APP_BUNDLE/Contents/MacOS/PinClip" "$APP_BUNDLE/Contents/MacOS/pinclip-recorder" "$APP_BUNDLE/Contents/MacOS/PinClip-PackWorker"; do
    OTOOL_OUT="$(otool -L "$BIN_CHECK")"
    echo "$OTOOL_OUT"
    # Universal binaries can have a header for each architecture. Only dependency rows are indented.
    NON_APPLE="$(awk '/^[[:blank:]]/ && NF && $1 !~ /^(\/System\/Library\/|\/usr\/lib\/)/ { print $1 }' <<< "$OTOOL_OUT")"
    if [[ -n "$NON_APPLE" ]]; then
        echo "Error: found unexpected non-Apple dynamic library dependencies in $BIN_CHECK:" >&2
        echo "$NON_APPLE" >&2
        exit 1
    fi
done
du -sh "$APP_BUNDLE"

if [[ "$CREATE_DMG" -eq 1 ]]; then
    LITE_SUFFIX=""
    if [[ "$LITE_MODE" -eq 1 ]]; then
        LITE_SUFFIX="-lite"
    fi
    DMG_NAME="PinClip-${APP_VERSION}-macos-${MODE}${LITE_SUFFIX}.dmg"
    DMG_PATH="$DIST_DIR/$DMG_NAME"
    STAGE_DIR="$(mktemp -d)"
    trap 'rm -rf "$STAGE_DIR"' EXIT
    cp -R "$APP_BUNDLE" "$STAGE_DIR/"
    ln -s /Applications "$STAGE_DIR/Applications"
    rm -f "$DMG_PATH"
    echo "==> Creating DMG: $DMG_PATH"
    for attempt in 1 2 3; do
        if hdiutil create -volname "PinClip" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"; then
            break
        fi
        if [[ "$attempt" -eq 3 ]]; then
            echo "Error: hdiutil create failed after 3 attempts" >&2
            exit 1
        fi
        echo "hdiutil busy (attempt $attempt/3), retrying in 3s..."
        sleep 3
    done
    ls -lh "$DMG_PATH"
fi

echo "==> Done! Launch with:"
echo "    open \"$APP_BUNDLE\""
