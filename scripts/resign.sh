#!/bin/bash
# 对已构建的 .app 重签名（固定自签身份 + hardened runtime）
# 用法: ./build/resign.sh "/Applications/Boring Notch.app"
#
# 身份解析顺序:
#   1. $BN_SIGN_IDENTITY
#   2. "Boring Notch Local Signing"（build/signing 里的自签证书）
#   3. 回退 ad-hoc ("-")
set -euo pipefail

APP="${1:-/Applications/Boring Notch.app}"
# 解析脚本真实位置（build/ 下是软链，真实文件在 scripts/）
SELF="${BASH_SOURCE[0]}"
[ -L "$SELF" ] && SELF="$(readlink "$SELF")"
HERE="$(cd "$(dirname "$SELF")" && pwd)"
ENT="$HERE/BoringNotch.entitlements"

IDENTITY="${BN_SIGN_IDENTITY:-Boring Notch Local Signing}"
if ! security find-identity -p codesigning 2>/dev/null | grep -qF "$IDENTITY"; then
  if [ -n "${BN_SIGN_IDENTITY:-}" ]; then
    echo "!! identity '$BN_SIGN_IDENTITY' not found in keychain" >&2
    exit 1
  fi
  echo "!! '$IDENTITY' not in keychain, falling back to ad-hoc (TCC resets every build)" >&2
  IDENTITY="-"
fi

echo "==> identity: $IDENTITY"
SIGN=(codesign -f -s "$IDENTITY" --options runtime --timestamp=none)

echo "==> signing frameworks (inner → outer)"
for fw in "$APP/Contents/Frameworks"/*.framework; do
  [ -d "$fw" ] || continue
  # 先签 framework 内所有 Mach-O 辅助可执行文件（含 Sparkle 的 XPC/Updater.app）
  while IFS= read -r -d '' bin; do
    if file -b "$bin" | grep -q "Mach-O"; then "${SIGN[@]}" "$bin"; fi
  done < <(find "$fw/Versions" -type f -perm -u+x -print0 2>/dev/null)
  # 再签嵌套 bundle（由内向外），最后签 framework 本身
  while IFS= read -r -d '' nested; do
    "${SIGN[@]}" "$nested"
  done < <(find "$fw/Versions" -maxdepth 3 \( -name "*.app" -o -name "*.xpc" \) -print0 2>/dev/null | sort -rz)
  "${SIGN[@]}" "$fw"
done

echo "==> signing XPC services"
HELPER_ENT="$HERE/../BoringNotchXPCHelper/BoringNotchXPCHelper.entitlements"
for xpc in "$APP/Contents/XPCServices"/*.xpc; do
  [ -d "$xpc" ] || continue
  if [ -f "$HELPER_ENT" ]; then
    "${SIGN[@]}" --entitlements "$HELPER_ENT" "$xpc"
  else
    "${SIGN[@]}" "$xpc"
  fi
done

echo "==> signing main binary with entitlements"
"${SIGN[@]}" --entitlements "$ENT" "$APP/Contents/MacOS/$(basename "$APP" .app)"

echo "==> signing app bundle"
"${SIGN[@]}" --entitlements "$ENT" "$APP"

echo "==> verify"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -3
echo "==> identity in use"
codesign -dvvv "$APP" 2>&1 | grep -E "^Identifier|^Authority|^TeamIdentifier|flags="
echo "==> designated requirement"
codesign -d -r- "$APP" 2>&1 | tail -1
echo "==> entitlements keys"
codesign -d --entitlements - "$APP" 2>/dev/null | grep -oE 'com\.apple\.security\.[a-z.-]+' | sort -u | sed 's/^/    /'
echo "done"
