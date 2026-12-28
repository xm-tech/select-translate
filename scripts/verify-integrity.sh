#!/bin/bash
# 回归：篡改 .app 内资源后，签名自检必须失败（防「自检只比证书根、不验证签名」回归）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP="$ROOT/dist/SelectTranslate.app"
BIN="$APP/Contents/MacOS/SelectTranslate"
[ -x "$BIN" ] || { echo "找不到 ${BIN}，请先 ./scripts/build.sh"; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TAMPER="$TMP_DIR/Tamper.app"
cp -R "$APP" "$TAMPER"
printf 'tampered' >> "$TAMPER/Contents/Resources/AppIcon.icns"

echo "==> codesign 应拒绝篡改副本"
if codesign --verify --strict "$TAMPER" >/dev/null 2>&1; then
    echo "FAIL codesign 竟然通过了篡改副本"
    exit 1
fi

echo "==> 自检应拒绝篡改副本"
set +e
"$TAMPER/Contents/MacOS/SelectTranslate" --security-selftest > "$ROOT/.tmp/verify-integrity.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
    echo "FAIL 篡改副本的 --security-selftest 仍然 exit 0"
    tail -5 "$ROOT/.tmp/verify-integrity.log"
    exit 1
fi
line="$(grep -E '签名：' "$ROOT/.tmp/verify-integrity.log" | tail -1 || true)"
echo "PASS 篡改副本被拒绝（exit ${rc}）${line:+：$line}"
