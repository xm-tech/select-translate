#!/bin/bash
# 打可分发压缩包：仓库根目录 SelectTranslate-<版本>.zip + .sha256（唯一的发布入口）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="SelectTranslate"
BUNDLE="$ROOT/dist/$APP_NAME.app"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/Info.plist")}"
ZIP="$ROOT/$APP_NAME-$VERSION.zip"

./scripts/build.sh

echo "==> 校验产物"
codesign --verify --strict --verbose=2 "$BUNDLE"
SIGN_INFO="$(codesign -dvv "$BUNDLE" 2>&1 || true)"
if printf '%s\n' "$SIGN_INFO" | grep -q "Authority=SelectTranslate Local Signing"; then
    if ! /usr/libexec/PlistBuddy -c 'Print :STExpectedCertRoot' "$BUNDLE/Contents/Info.plist" >/dev/null 2>&1; then
        echo "FAIL 已签名但产物缺少 STExpectedCertRoot（诊断字段）" >&2
        exit 1
    fi
    echo "==> 签名身份：本地自签名证书"
else
    if [[ "${ALLOW_ADHOC_RELEASE:-0}" != "1" ]]; then
        echo "FAIL 当前产物为 ad-hoc/其他签名，发布包启动后会进入受限模式。" >&2
        echo "     如确实要打调试包，请显式传 ALLOW_ADHOC_RELEASE=1。" >&2
        exit 1
    fi
    echo "==> 警告：ad-hoc 发布包（启动会进入受限模式）"
fi

echo "==> 打包"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --sequesterRsrc --keepParent "$BUNDLE" "$ZIP"
shasum -a 256 "$ZIP" | tee "$ZIP.sha256"
echo "==> 完成：$ZIP"
