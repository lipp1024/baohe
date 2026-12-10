#!/bin/bash
# 原生版 dev 唯一入口:清掉残留 dev 实例 → 生成工程 → 编译 Debug → 启动。
# Debug 版 bundle id = app.baohe.desktop.dev、名为「宝盒 Dev」,数据目录与正式版隔离;
# 正式版 0.4.x 的进程同名 pbox,这里只按 .app 路径匹配 dev 实例,绝不误杀正式版。
#
#   bash Tools/dev.sh            # 编译并启动
#   bash Tools/dev.sh --no-run   # 只编译
#   bash Tools/dev.sh --logs     # 启动后跟日志
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/DerivedData/Build/Products/Debug/宝盒 Dev.app"

pkill -f "宝盒 Dev.app/Contents/MacOS/pbox" 2>/dev/null || true

[ -f Tools/signing.local.sh ] && source Tools/signing.local.sh
export PBOX_TEAM_ID="${PBOX_TEAM_ID:-}"
xcodegen generate --quiet
# 签名:默认 ad-hoc(谁 clone 下来都能编)。ad-hoc 每次编译签名都会变,屏幕录制等授权可能要重新勾选;
# 想要稳定身份就设 PBOX_SIGN_IDENTITY(+ PBOX_TEAM_ID),可写进不入库的 Tools/signing.local.sh。
SIGN_OVERRIDE=()
if [ -n "${PBOX_SIGN_IDENTITY:-}" ]; then
  SIGN_OVERRIDE=(CODE_SIGN_IDENTITY="$PBOX_SIGN_IDENTITY")
  echo "ℹ️  Debug 签名身份:$PBOX_SIGN_IDENTITY"
else
  echo "ℹ️  Debug 用 ad-hoc 签名(设 PBOX_SIGN_IDENTITY 可换成固定证书)"
fi
mkdir -p build
set +e
xcodebuild -project Baohe.xcodeproj -scheme Baohe -configuration Debug \
  -derivedDataPath build/DerivedData "${SIGN_OVERRIDE[@]}" build >build/last-build.log 2>&1
status=$?
set -e
grep -E "error:|warning:" build/last-build.log | grep -v appintentsmetadataprocessor | sort -u || true
if [ $status -ne 0 ]; then
  echo "❌ 编译失败(完整日志 build/last-build.log)"
  exit $status
fi
echo "✅ 编译成功"

[[ " $* " == *" --no-run "* ]] && exit 0

open "$APP"
echo "🚀 已启动 宝盒 Dev"
if [[ " $* " == *" --logs "* ]]; then
  log stream --level info --predicate 'subsystem == "app.baohe.desktop.dev"'
fi
