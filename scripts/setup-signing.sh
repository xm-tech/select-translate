#!/bin/bash
# 为「划词翻译」准备一个稳定的本地签名身份。
#
# 背景：ad-hoc 签名（codesign --sign -）的「指定要求」包含 cdhash，每次重新构建
# 都会变化，macOS 就会把原先授予的辅助功能 / 屏幕录制权限视为另一个 App，
# 表现为「系统设置里开关明明是打开的，App 却一直提示未授权」。
#
# 这个脚本用 openssl 生成一张自签名的 code-signing 证书，导入到**仓库之外**的独立
# keychain（默认 ~/Library/Application Support/SelectTranslate/signing/signing.keychain-db）。
# 这样任何能读代码仓库的人都拿不到签名私钥。
#
# keychain 密码是随机生成的，并存进「登录钥匙串」（service
# com.maxion.selecttranslate.signing / account keychain-password），脚本不落明文。
#
# 用法：
#   ./scripts/setup-signing.sh           第一次或证书丢失时
#   SIGNING_DIR=/path ./scripts/setup-signing.sh   自定义位置
#
# 兼容旧版本：如果项目里还有 .signing/，脚本会把它迁移到新位置并改用随机密码，
# 证书本身不变，App 身份不变，系统授权继续有效。
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIGN_DIR="${SIGNING_DIR:-$HOME/Library/Application Support/SelectTranslate/signing}"
KC="$SIGN_DIR/signing.keychain-db"
CERT_NAME="SelectTranslate Local Signing"
PASS_SERVICE="com.maxion.selecttranslate.signing"
PASS_ACCOUNT="keychain-password"
LEGACY_DIR="$ROOT/.signing"
LEGACY_PASS="selecttranslate-local"

mkdir -p "$SIGN_DIR"
chmod 700 "$SIGN_DIR"

# ---- 迁移旧的仓库内 keychain ----
if [[ -f "$LEGACY_DIR/signing.keychain-db" && ! -f "$KC" ]]; then
    echo "==> 发现仓库内的旧签名 keychain，迁移到：$SIGN_DIR"
    for f in signing.keychain-db cert.pem key.pem identity.p12; do
        [[ -f "$LEGACY_DIR/$f" ]] && mv "$LEGACY_DIR/$f" "$SIGN_DIR/$f"
    done
    chmod 600 "$SIGN_DIR"/* 2>/dev/null || true
    NEW_PASS="$(openssl rand -hex 24)"
    if security set-keychain-password -o "$LEGACY_PASS" -p "$NEW_PASS" "$KC"; then
        security add-generic-password -U -s "$PASS_SERVICE" -a "$PASS_ACCOUNT" \
            -w "$NEW_PASS" -T /usr/bin/security >/dev/null
    else
        echo "!! 旧 keychain 密码不是默认值，迁移后需要重新生成证书" >&2
    fi
fi

# ---- keychain 密码：环境变量 > 登录钥匙串 ----
if [[ -n "${SIGNING_KEY_PASS:-}" ]]; then
    KC_PASS="$SIGNING_KEY_PASS"
elif security find-generic-password -s "$PASS_SERVICE" -a "$PASS_ACCOUNT" >/dev/null 2>&1; then
    KC_PASS="$(security find-generic-password -s "$PASS_SERVICE" -a "$PASS_ACCOUNT" -w)"
else
    KC_PASS="$(openssl rand -hex 24)"
    security add-generic-password -U -s "$PASS_SERVICE" -a "$PASS_ACCOUNT" \
        -w "$KC_PASS" -T /usr/bin/security >/dev/null
    echo "==> 已生成随机 keychain 密码，并存入登录钥匙串（${PASS_SERVICE}）"
fi

if [[ ! -f "$SIGN_DIR/cert.pem" || ! -f "$SIGN_DIR/identity.p12" ]]; then
    echo "==> 生成自签名证书"
    # 清掉半成品，保证失败后重跑可自愈
    rm -f "$SIGN_DIR/cert.pem" "$SIGN_DIR/key.pem" "$SIGN_DIR/identity.p12"
    # 用临时配置文件写扩展，避免依赖 OpenSSL 3 的 -addext（系统自带 LibreSSL 不一定支持）
    EXT_CNF="$(mktemp "${TMPDIR:-/tmp}/st-req.XXXXXX")"
    cat > "$EXT_CNF" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_req
prompt = no

[dn]
CN = $CERT_NAME
O = SelectTranslate Local

[v3_req]
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 \
        -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" \
        -days 3650 -nodes -config "$EXT_CNF"
    rm -f "$EXT_CNF"
    # macOS 的 security import 只认传统 PBE 的 p12：OpenSSL 3 需要 -legacy，LibreSSL 默认即可。
    P12_HELP="$(openssl pkcs12 -help 2>&1 || true)"
    if printf '%s\n' "$P12_HELP" | grep -q -- '-legacy'; then
        KC_PASS="$KC_PASS" openssl pkcs12 -export -legacy \
            -out "$SIGN_DIR/identity.p12" -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" \
            -passout env:KC_PASS -name "$CERT_NAME"
    else
        KC_PASS="$KC_PASS" openssl pkcs12 -export \
            -out "$SIGN_DIR/identity.p12" -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" \
            -passout env:KC_PASS -name "$CERT_NAME"
    fi
fi
chmod 600 "$SIGN_DIR"/* 2>/dev/null || true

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
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KC" >/dev/null 2>&1 || true
fi

HASH="$(security find-certificate -c "$CERT_NAME" -p "$KC" | openssl x509 -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
echo "==> 签名身份就绪：$CERT_NAME"
echo "    证书 SHA-1：$HASH"
echo "    keychain：${KC}（密码在登录钥匙串 ${PASS_SERVICE}）"
echo
echo "下一步：./scripts/build.sh && ./scripts/install.sh"
