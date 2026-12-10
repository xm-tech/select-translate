#!/bin/bash
# 为「划词翻译」准备一个稳定的本地签名身份。
#
# 背景：ad-hoc 签名（codesign --sign -）的「指定要求」包含 cdhash，每次重新构建
# 都会变化，macOS 就会把原先授予的辅助功能 / 屏幕录制权限视为另一个 App，
# 表现为「系统设置里开关明明是打开的，App 却一直提示未授权」。
#
# 这个脚本用 openssl 生成一张自签名的 code-signing 证书，导入到项目内的独立
# keychain（.signing/signing.keychain-db，不放进登录钥匙串，也不需要你的密码），
# 之后 scripts/build.sh 会自动用这个身份签名。证书不变，App 身份就不变，
# 更新后系统授权继续有效。
#
# 用法：./scripts/setup-signing.sh        （只在第一次或证书丢失时需要跑）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIGN_DIR="$ROOT/.signing"
KC="$SIGN_DIR/signing.keychain-db"
KC_PASS="selecttranslate-local"
CERT_NAME="SelectTranslate Local Signing"

mkdir -p "$SIGN_DIR"

if [[ ! -f "$SIGN_DIR/cert.pem" ]]; then
    echo "==> 生成自签名证书"
    openssl req -x509 -newkey rsa:2048 \
        -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" \
        -days 3650 -nodes -subj "/CN=$CERT_NAME/O=SelectTranslate Local" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" 2>/dev/null
    # macOS 的 security import 只认传统 PBE 的 p12
    openssl pkcs12 -export -legacy \
        -out "$SIGN_DIR/identity.p12" -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" \
        -passout pass:"$KC_PASS" -name "$CERT_NAME" 2>/dev/null
fi

if [[ ! -f "$KC" ]]; then
    echo "==> 创建签名用 keychain：$KC"
    security create-keychain -p "$KC_PASS" "$KC"
fi
security set-keychain-settings -lut 21600 "$KC" >/dev/null 2>&1 || true
security unlock-keychain -p "$KC_PASS" "$KC" >/dev/null

if ! security find-certificate -c "$CERT_NAME" "$KC" >/dev/null 2>&1; then
    echo "==> 导入证书与私钥"
    security import "$SIGN_DIR/identity.p12" -k "$KC" -P "$KC_PASS" \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null
    # 允许 codesign 在无交互的情况下使用私钥
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KC" >/dev/null 2>&1 || true
fi

HASH="$(security find-certificate -c "$CERT_NAME" -p "$KC" | openssl x509 -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
echo "==> 签名身份就绪：$CERT_NAME"
echo "    证书 SHA-1：$HASH"
echo "    keychain：$KC"
echo
echo "下一步：./scripts/build.sh && ./scripts/install.sh"
