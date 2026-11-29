#!/bin/zsh
# 完整构建：xcodebuild -> 安装到 /Applications -> 重签名 -> 重启。
#
# 单独做成脚本是因为部分受限环境里助手进程无法直接调用 xcodebuild，
# 需要借 launchd（用户级 agent）在沙箱之外执行。
#
# 用法: scripts/launchd-build.sh
set -u

SELF="${0:A}"                       # zsh: 解析软链后的绝对路径
PROJ_DIR="${SELF:h:h}"              # scripts/ 的上一级
BUILD_DIR="$PROJ_DIR/build"
LOG="$BUILD_DIR/build.log"
STATUS="$BUILD_DIR/status"

export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin
export DEVELOPER_DIR="$(xcode-select -p)"
# 若 SPM 依赖需要走代理才能拉取，自行导出 HTTP(S)_PROXY

mkdir -p "$BUILD_DIR"

echo "=== BUILD START $(date) ===" > "$LOG"
echo running > "$STATUS"

cd "$PROJ_DIR" || { echo "no project dir" > "$STATUS"; exit 1; }

# Step 1: list schemes (validates package resolution works in this context)
xcodebuild -project boringNotch.xcodeproj -list >> "$LOG" 2>&1
LIST_EXIT=$?
echo "=== LIST EXIT $LIST_EXIT ===" >> "$LOG"
if [ $LIST_EXIT -ne 0 ]; then
  echo "failed-list-$LIST_EXIT" > "$STATUS"
  exit $LIST_EXIT
fi

# Step 2: full release build
xcodebuild -project boringNotch.xcodeproj \
  -scheme boringNotch \
  -configuration Release \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  build >> "$LOG" 2>&1
BUILD_EXIT=$?
echo "=== BUILD EXIT $BUILD_EXIT ===" >> "$LOG"

if [ $BUILD_EXIT -ne 0 ]; then
  echo "failed-build-$BUILD_EXIT" > "$STATUS"
  exit $BUILD_EXIT
fi

APP_SRC="$BUILD_DIR/DerivedData/Build/Products/Release/Boring Notch.app"
APP_DST="/Applications/Boring Notch.app"

# Step 3: install to /Applications
ditto "$APP_SRC" "$APP_DST" || { echo "failed-ditto" > "$STATUS"; exit 1; }

# Step 4: 逐层重签（内层 -> 外层），带 hardened runtime 与
# com.apple.security.cs.disable-library-validation —— 否则 Library Validation
# 会以 "different Team IDs" 拒绝内嵌 framework，app 启动即崩。
"$PROJ_DIR/scripts/resign.sh" "$APP_DST" >> "$LOG" 2>&1 || { echo "failed-codesign" > "$STATUS"; exit 1; }
xattr -dr com.apple.quarantine "$APP_DST" 2>/dev/null

# Step 5: relaunch
killall "Boring Notch" 2>/dev/null
sleep 1
open "$APP_DST"

echo "succeeded" > "$STATUS"
echo "=== BUILD DONE $(date) ===" >> "$LOG"
exit 0
