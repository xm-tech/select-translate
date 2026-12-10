#!/bin/bash
# 打可分发压缩包：dist/SelectTranslate-<版本>.zip + .sha256
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="SelectTranslate"
BUNDLE="$ROOT/dist/$APP_NAME.app"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/Info.plist" 2>/dev/null || echo 1.2)}"
ZIP="$ROOT/dist/$APP_NAME-$VERSION.zip"

./scripts/build.sh

echo "==> 打包"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --sequesterRsrc --keepParent "$BUNDLE" "$ZIP"
shasum -a 256 "$ZIP" | tee "$ZIP.sha256"

if codesign -dv "$BUNDLE" 2>&1 | grep -q "Authority=SelectTranslate Local Signing"; then
    echo "==> 签名身份：本地自签名证书（接收方需在「隐私与安全性」里允许，并自行开启辅助功能/屏幕录制）"
else
    echo "==> 签名身份：ad-hoc"
    echo "    接收方每次更新都可能需要重新授权；建议用自己的 Apple 开发者证书重新签名后再分发。"
fi
echo "==> 完成：$ZIP"
