#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MACOS_PKG_DIR="$ROOT_DIR/macos"
BUILD_DIR="$ROOT_DIR/build"
APP_NAME="btScreen"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SHORTCUTS_RES_DIR="$RESOURCES_DIR/Shortcuts"
SHORTCUTS_BUILD_DIR="$BUILD_DIR/Shortcuts"
STUB_NAME="BTScreenDeviceStub"
BUNDLE_ID="com.btscreen.app"
STUB_BUNDLE_ID="com.btscreen.devicestub.helper"
APP_VERSION="${APP_VERSION:-1.4.0-rc.3}"
BUILD_NUMBER="${BUILD_NUMBER:-10}"
GITHUB_REPO="${GITHUB_REPO:-redPeak5421/btScreen}"
UNIVERSAL_BUILD="${UNIVERSAL_BUILD:-0}"
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

# Auto-select compatible macOS SDK only when active developer dir is CommandLineTools and lacks SwiftUIMacros
if [[ -z "${SDKROOT:-}" ]] && [[ "$(xcode-select -p 2>/dev/null || true)" == "/Library/Developer/CommandLineTools" ]]; then
    CLT_SDKS="/Library/Developer/CommandLineTools/SDKs"
    if [[ ! -f "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]]; then
        for candidate in "$CLT_SDKS"/MacOSX26*.sdk "$CLT_SDKS"/MacOSX15*.sdk "$CLT_SDKS"/MacOSX14*.sdk; do
            if [[ -d "$candidate" ]]; then
                export SDKROOT="$candidate"
                echo "==> Using compatible SDKROOT: $SDKROOT"
                break
            fi
        done
    fi
fi

ARCH_ARGS=()
if [[ "$UNIVERSAL_BUILD" == "1" ]]; then
    ARCH_ARGS=(--arch arm64 --arch x86_64)
    echo "==> [1/6] Building Universal (arm64 + x86_64) $APP_NAME & $STUB_NAME (release)..."
else
    echo "==> [1/6] Building $APP_NAME & $STUB_NAME (release) via Swift Package Manager..."
fi

if [[ ! -f "$MACOS_PKG_DIR/Package.swift" ]]; then
    echo "Error: macOS Swift package not found at $MACOS_PKG_DIR/Package.swift" >&2
    exit 1
fi

cd "$MACOS_PKG_DIR"
swift build -c release ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}

BIN_DIR="$(swift build -c release ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"
EXECUTABLE_SRC="$BIN_DIR/$APP_NAME"
STUB_EXECUTABLE_SRC="$BIN_DIR/$STUB_NAME"

if [[ ! -f "$EXECUTABLE_SRC" ]]; then
    echo "Error: Built executable not found at $EXECUTABLE_SRC" >&2
    exit 1
fi

if [[ ! -f "$STUB_EXECUTABLE_SRC" ]]; then
    echo "Error: Built helper executable not found at $STUB_EXECUTABLE_SRC" >&2
    exit 1
fi

echo "==> [2/6] Generating macOS AppIcon.icns..."
mkdir -p "$BUILD_DIR"
ICON_PATH="$BUILD_DIR/AppIcon.icns"
swift "$SCRIPT_DIR/generate_icon.swift" "$ICON_PATH"

echo "==> [3/6] Pre-signing universal iOS .shortcut templates (for no-Apple-ID offline mode)..."
mkdir -p "$SHORTCUTS_BUILD_DIR"
swift "$SCRIPT_DIR/generate_signed_shortcuts.swift" "$SHORTCUTS_BUILD_DIR"

echo "==> [4/6] Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$SHORTCUTS_RES_DIR"

cp "$EXECUTABLE_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

cp "$STUB_EXECUTABLE_SRC" "$HELPERS_DIR/$STUB_NAME"
chmod +x "$HELPERS_DIR/$STUB_NAME"

cp "$ICON_PATH" "$RESOURCES_DIR/AppIcon.icns"

if compgen -G "$SHORTCUTS_BUILD_DIR/*.shortcut" > /dev/null; then
    cp "$SHORTCUTS_BUILD_DIR"/*.shortcut "$SHORTCUTS_RES_DIR/"
fi

echo "==> [5/6] Writing Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>btScreen</string>
    <key>CFBundleExecutable</key>
    <string>btScreen</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>btScreen</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>BTScreenGitHubRepo</key>
    <string>${GITHUB_REPO}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>btScreen 需要使用蓝牙将本机 Mac 广播为标准蓝牙键鼠外设，以便在无需 Apple ID 或客户端的情况下直连控制您的 iPhone、iPad 或 Windows 电脑。</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>btScreen 需要使用蓝牙将本机 Mac 广播为标准蓝牙键鼠外设，以便在无需 Apple ID 或客户端的情况下直连控制您的 iPhone、iPad 或 Windows 电脑。</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>btScreen 需要访问本地局域网以发现并加密连接同网段的 Windows 助手（btScreen-WinAgent）及进行局域网文件与剪贴板高速互传。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_btscreen._tcp</string>
        <string>_btscreen-http._tcp</string>
    </array>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "==> [6/6] Signing helper & bundle ($BUNDLE_ID, identity: $SIGN_IDENTITY)..."
codesign --force --sign "$SIGN_IDENTITY" --identifier "$STUB_BUNDLE_ID" "$HELPERS_DIR/$STUB_NAME"
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo ""
echo "Build succeeded!"
echo "App bundle: $APP_BUNDLE"
echo "Install to /Applications with: scripts/install_app.sh"
