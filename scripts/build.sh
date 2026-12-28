#!/bin/bash
# 构建 SelectTranslate.app（直接调用 swiftc，绕开 SwiftPM 在受限沙箱下的 manifest 编译问题）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="SelectTranslate"
BUNDLE_ID="com.maxion.selecttranslate"
BUNDLE="$ROOT/dist/$APP_NAME.app"
TMP="$ROOT/.tmp"
CACHE="$TMP/modcache"
SOURCES="$ROOT/Sources/SelectTranslate"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/Info.plist" 2>/dev/null || echo 1.7)}"
TARGET_ARCH="${TARGET_ARCH:-arm64}"

mkdir -p "$TMP" "$CACHE"

echo "==> 检查 SDK 版本"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SDK_MAJOR="${SDK_VERSION%%.*}"
APPLE_DEFINE=""
SOURCE_FILES=("$SOURCES"/*.swift)
if [ "${SDK_MAJOR}" -lt 26 ]; then
  echo "    当前 SDK 为 ${SDK_VERSION}（< 26），跳过 Apple 本地翻译模块"
  APPLE_DEFINE="-DNO_APPLE_TRANSLATION"
  SOURCE_FILES=()
  for f in "$SOURCES"/*.swift; do
    case "$(basename "$f")" in
      AppleTranslator.swift|AppleLanguagePackWindow.swift) ;;
      *) SOURCE_FILES+=("$f") ;;
    esac
  done
else
  echo "    当前 SDK 为 ${SDK_VERSION}，启用 Apple 本地翻译"
fi

echo "==> 编译 Swift 源码"
swiftc -O -swift-version 5 \
  -target "$TARGET_ARCH-apple-macos13.0" \
  -module-cache-path "$CACHE" \
  ${APPLE_DEFINE} \
  "${SOURCE_FILES[@]}" \
  -o "$TMP/$APP_NAME"

echo "==> 生成图标"
if [ ! -f "$ROOT/app/AppIcon.icns" ]; then
  "$TMP/$APP_NAME" --icon "$TMP/icon-1024.png" >/dev/null
  ICONSET="$TMP/AppIcon.iconset"
  rm -rf "$ICONSET"
  mkdir -p "$ICONSET"
  for spec in "16 16x16" "32 16x16@2x" "32 32x32" "64 32x32@2x" "128 128x128" "256 128x128@2x" "256 256x256" "512 256x256@2x" "512 512x512" "1024 512x512@2x"; do
    set -- $spec
    sips -z "$1" "$1" "$TMP/icon-1024.png" --out "$ICONSET/icon_$2.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ROOT/app/AppIcon.icns"
fi

echo "==> 组装 $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$TMP/$APP_NAME" "$BUNDLE/Contents/MacOS/$APP_NAME"
cp "$ROOT/app/Info.plist" "$BUNDLE/Contents/Info.plist"
cp "$ROOT/app/AppIcon.icns" "$BUNDLE/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true

# 本地稳定签名身份：用自签名证书签名后，App 的「指定要求」由证书决定，
# 重建不会改变身份，系统授权（辅助功能/屏幕录制）不会因为更新而失效。
# 签名身份放在仓库之外：任何能读仓库的人都不应拿到签名私钥。
SIGNING_DIR="${SIGNING_DIR:-$HOME/Library/Application Support/SelectTranslate/signing}"
SIGNING_KEYCHAIN="${SIGNING_KEYCHAIN:-$SIGNING_DIR/signing.keychain-db}"
SIGNING_CERT_NAME="${SIGNING_CERT_NAME:-SelectTranslate Local Signing}"
SIGNING_HASH=""

load_signing_identity() {
    if [[ -z "${SIGNING_KEY_PASS:-}" ]]; then
        # keychain 密码本身也存在登录钥匙串里，脚本不落明文。
        SIGNING_KEY_PASS="$(security find-generic-password -s com.maxion.selecttranslate.signing -a keychain-password -w 2>/dev/null || true)"
    fi
    SIGNING_HASH=""
    if [[ -f "$SIGNING_KEYCHAIN" ]]; then
        security unlock-keychain -p "$SIGNING_KEY_PASS" "$SIGNING_KEYCHAIN" >/dev/null 2>&1 || true
        SIGNING_HASH="$(security find-certificate -c "$SIGNING_CERT_NAME" -p "$SIGNING_KEYCHAIN" 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha1 2>/dev/null | cut -d= -f2 | tr -d ':')"
    fi
}

load_signing_identity
# 还没有签名身份（全新克隆 / CI）：自动生成一个，避免 ad-hoc 签名让 App 启动时
# 因缺少 STExpectedCertRoot 进入「受限模式」（什么都不能做）。
# 注意：只在 keychain 文件不存在时自动生成，已存在但解锁失败时不碰它（避免密码错乱）。
# 需要纯 ad-hoc 构建时传 AUTO_SIGNING=0。
if [[ -z "$SIGNING_HASH" && ! -f "$SIGNING_KEYCHAIN" && "${AUTO_SIGNING:-1}" != "0" ]]; then
    echo "==> 尚未准备本地签名身份，自动运行 scripts/setup-signing.sh（AUTO_SIGNING=0 可关闭）"
    if "$ROOT/scripts/setup-signing.sh" >/dev/null; then
        load_signing_identity
    else
        echo "    自动准备签名身份失败，退回 ad-hoc 签名" >&2
    fi
fi

# 把预期证书根写进 Info.plist，App 启动时据此做签名自检（防替换）。
if [[ -n "$SIGNING_HASH" ]]; then
    PLIST="$BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :STExpectedCertRoot" "$PLIST" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :STExpectedCertRoot string $SIGNING_HASH" "$PLIST" >/dev/null 2>&1 || true
fi

# hardened runtime：禁 DYLD 注入等常见手法；排障时可 HARDENED_RUNTIME=0 关闭。
RUNTIME_FLAG="--options runtime"
if [[ "${HARDENED_RUNTIME:-1}" == "0" ]]; then
    RUNTIME_FLAG=""
    echo "==> 注意：HARDENED_RUNTIME=0，本次未启用加固运行时"
fi

if [[ -n "$SIGNING_HASH" ]]; then
    echo "==> 签名（本地自签名证书 + hardened runtime，更新后无需重新授权）"
    codesign --force --sign "$SIGNING_HASH" --keychain "$SIGNING_KEYCHAIN" \
        $RUNTIME_FLAG --identifier "$BUNDLE_ID" --timestamp=none "$BUNDLE" 2>&1 | sed 's/^/    /'
else
    echo "==> 签名（ad-hoc；每次重建都会让系统授权失效，且 App 启动会进入受限模式）"
    echo "    建议运行一次 scripts/setup-signing.sh（或不要设 AUTO_SIGNING=0）"
    codesign --force --sign - $RUNTIME_FLAG --identifier "$BUNDLE_ID" --timestamp=none "$BUNDLE" 2>&1 | sed 's/^/    /'
fi

echo "==> 完成：$BUNDLE"
codesign -dv --verbose=2 "$BUNDLE" 2>&1 | grep -E "Identifier|Authority|TeamIdentifier|flags=|Signature" | sed 's/^/    /' || true
if [[ -n "$SIGNING_HASH" ]]; then
    echo "    证书根（供自检核对）：$SIGNING_HASH"
fi
