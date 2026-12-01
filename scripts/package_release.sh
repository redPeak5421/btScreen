#!/usr/bin/env bash
# Build Universal (Apple Silicon arm64 + Intel x86_64) btScreen release and package
# distributable macOS installers (.dmg, .pkg, .zip + SHA-256 checksums).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$BUILD_DIR/dist"
APP_NAME="btScreen"
APP_VERSION="${APP_VERSION:-1.3.0}"
BUILD_NUMBER="${BUILD_NUMBER:-4}"
BUNDLE_ID="com.btscreen.app"

APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
ICON_PATH="$BUILD_DIR/AppIcon.icns"

ARTIFACT_BASENAME="${APP_NAME}-${APP_VERSION}-macOS-Universal"
DMG_PATH="$DIST_DIR/${ARTIFACT_BASENAME}.dmg"
PKG_PATH="$DIST_DIR/${ARTIFACT_BASENAME}.pkg"
ZIP_PATH="$DIST_DIR/${ARTIFACT_BASENAME}.zip"
CHECKSUM_PATH="$DIST_DIR/SHA256SUMS.txt"

echo "========================================================"
echo "  Packaging ${ARTIFACT_BASENAME}"
echo "========================================================"

# 1. Build Universal Binary (arm64 + x86_64) release bundle
UNIVERSAL_BUILD=1 APP_VERSION="$APP_VERSION" BUILD_NUMBER="$BUILD_NUMBER" /bin/bash "$SCRIPT_DIR/build_app.sh"

echo "==> Verifying Universal Binary architectures..."
MAIN_ARCHS="$(lipo -archs "$APP_BUNDLE/Contents/MacOS/$APP_NAME")"
STUB_ARCHS="$(lipo -archs "$APP_BUNDLE/Contents/Helpers/BTScreenDeviceStub")"
echo "    $APP_NAME architectures:       $MAIN_ARCHS"
echo "    BTScreenDeviceStub architectures: $STUB_ARCHS"

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

# 2. Create Distributable .dmg Disk Image (with /Applications symlink & README)
echo "==> Building DMG installer: $DMG_PATH"
DMG_STAGE="$(mktemp -d /tmp/btscreen-dmg-stage.XXXXXX)"
cleanup() {
    rm -rf "$DMG_STAGE" "${PKG_WORK:-}"
}
trap cleanup EXIT

touch "$DMG_STAGE/.metadata_never_index"
ditto "$APP_BUNDLE" "$DMG_STAGE/${APP_NAME}.app"
ln -s /Applications "$DMG_STAGE/Applications"

if [[ -f "$ICON_PATH" ]]; then
    cp "$ICON_PATH" "$DMG_STAGE/.VolumeIcon.icns"
    if [[ -x "/usr/bin/SetFile" ]]; then
        /usr/bin/SetFile -a C "$DMG_STAGE" || true
    fi
fi

cat > "$DMG_STAGE/首次安装与权限说明.txt" <<EOF
============================================================
  btScreen v${APP_VERSION} — 蓝牙跨屏键鼠 & 无感文件互传（macOS 14.0+）
============================================================

【一、安装步骤】
1. 将窗口中的「btScreen.app」拖入右侧「Applications（应用程序）」文件夹。
2. 首次打开提示（针对未经过 Apple 公证的分发包）：
   • 在「应用程序」中按住 Control 键（或右键）点击「btScreen」→ 选择「打开」；
   • 若系统弹出安全性拦截，打开「系统设置 → 隐私与安全性」，拉到底部点击「仍要打开（Open Anyway）」。

【二、必开系统权限（仅首次）】
1. 蓝牙权限：首次启动弹窗点击「允许」（将 Mac 模拟为标准蓝牙键鼠外设）。
2. 辅助功能权限：前往「系统设置 → 隐私与安全性 → 辅助功能」，开启「btScreen」开关
   （若覆盖更新旧版本，请将辅助功能中的 btScreen 开关「先关再开」刷新一次）。

【三、连接手机与核心能力】
• 系统支持：Mac 需 macOS 14.0+（Apple Silicon / Intel 通用）；
            手机需 iOS 15.0+ / iPadOS 15.0+（纯键鼠最低支持 iOS 13.4+）。
• 零手机客户端：无需登录相同 Apple ID，iPhone 在「设置 → 蓝牙」直接连接 Mac 即可。
• 多屏边缘穿梭：在「连接与多屏」画板中摆好手机方位，鼠标推向屏幕边缘自动滑入手机，回滑自动返回 Mac。
• ⌘+Tab 独立应用：每台在线手机自动在 Mac 的 ⌘+Tab 中显示为独立应用图标，一键秒切。
• 无感传文件 & 跨机粘贴：在左侧「无感互传」页按向导绑定一次快捷指令后，拖入文件或按 ⌘+⇧+V 即刻送达手机。
• 应用内升级：在「版本与更新」页（或按 ⌘+U）可直连 GitHub Releases 检查更新并自动完成 SHA-256 校验与替换升级。
EOF

sync
DMG_OK=0
for attempt in 1 2 3 4 5; do
    if hdiutil create \
        -fs HFS+ \
        -volname "${APP_NAME} ${APP_VERSION}" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "$DMG_PATH" >/dev/null 2>&1; then
        DMG_OK=1
        break
    fi
    sleep 1
done

if [[ "$DMG_OK" != "1" ]]; then
    echo "    Retrying DMG creation with verbose output..."
    hdiutil create \
        -fs HFS+ \
        -volname "${APP_NAME} ${APP_VERSION}" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$DMG_PATH"
fi

# 3. Create Standard macOS .pkg Installer (installs cleanly to /Applications/btScreen.app)
echo "==> Building PKG installer: $PKG_PATH"
PKG_WORK="$(mktemp -d /tmp/btscreen-pkg-work.XXXXXX)"
PKG_ROOT="$PKG_WORK/root"
mkdir -p "$PKG_ROOT/Applications"
ditto "$APP_BUNDLE" "$PKG_ROOT/Applications/${APP_NAME}.app"

COMPONENT_PLIST="$PKG_WORK/component.plist"
pkgbuild --analyze --root "$PKG_ROOT" "$COMPONENT_PLIST" >/dev/null
# Disable bundle relocation so Installer always places/updates /Applications/btScreen.app deterministically
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$COMPONENT_PLIST" 2>/dev/null || true

RAW_COMPONENT_PKG="$PKG_WORK/btscreen-component.pkg"
pkgbuild \
    --root "$PKG_ROOT" \
    --component-plist "$COMPONENT_PLIST" \
    --identifier "${BUNDLE_ID}.pkg" \
    --version "$APP_VERSION" \
    --install-location "/" \
    "$RAW_COMPONENT_PKG" >/dev/null

DIST_XML="$PKG_WORK/distribution.xml"
cat > "$DIST_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>btScreen ${APP_VERSION}</title>
    <organization>com.btscreen</organization>
    <domains enable_anyone="true" enable_currentUserHome="false" enable_localSystem="true"/>
    <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="14.0"/>
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="default">
            <line choice="${BUNDLE_ID}.pkg"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="${BUNDLE_ID}.pkg" visible="false">
        <pkg-ref id="${BUNDLE_ID}.pkg"/>
    </choice>
    <pkg-ref id="${BUNDLE_ID}.pkg" version="${APP_VERSION}" onConclusion="none">btscreen-component.pkg</pkg-ref>
</installer-gui-script>
EOF

productbuild \
    --distribution "$DIST_XML" \
    --package-path "$PKG_WORK" \
    --version "$APP_VERSION" \
    "$PKG_PATH" >/dev/null

# 4. Create Distributable .zip Archive (preserving macOS extended attributes & signatures)
echo "==> Building ZIP archive: $ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

# 5. Generate SHA-256 Checksums
echo "==> Generating SHA256SUMS.txt..."
(
    cd "$DIST_DIR"
    shasum -a 256 \
        "$(basename "$DMG_PATH")" \
        "$(basename "$PKG_PATH")" \
        "$(basename "$ZIP_PATH")" > "$(basename "$CHECKSUM_PATH")"
)

echo ""
echo "========================================================"
echo "  Release Packaging Succeeded!"
echo "========================================================"
ls -lh "$DIST_DIR"
echo ""
cat "$CHECKSUM_PATH"
