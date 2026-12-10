#!/bin/bash
# 原生模块打包:.pboxmod v2(UI bundle + 逻辑进程,通用二进制,Developer ID 签名 + ed25519 清单签名)。
#   bash Tools/build_module.sh <id>          # 正式包 → dist/modules/<id>-<ver>.pboxmod
#   bash Tools/build_module.sh <id> --dev    # 开发者模式包(ad-hoc 签名、dev:true、无 ed25519 签名)
# 正式包需要 ed25519 私钥:PBOX_MODULE_KEY=<私钥文件路径>(32 字节种子 hex,绝不入库)。
set -euo pipefail
cd "$(dirname "$0")/.."

ID="${1:?用法:build_module.sh <id> [--dev]}"
DEV=0
if [[ " $* " == *" --dev "* ]]; then DEV=1; fi
MANIFEST="Modules/$ID/module.json"
[ -f "$MANIFEST" ] || MANIFEST="Examples/$ID/module.json"   # 示例模块
[ -f "$MANIFEST" ] || { echo "❌ 没有 $MANIFEST"; exit 1; }
VERSION=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['version'])" "$MANIFEST")
KEY="${PBOX_MODULE_KEY:-}"
if [ $DEV -eq 0 ] && [ ! -f "$KEY" ]; then echo "❌ 正式包需要 PBOX_MODULE_KEY=<私钥文件>(开发调试请加 --dev)"; exit 1; fi

[ -f Tools/signing.local.sh ] && source Tools/signing.local.sh
export PBOX_TEAM_ID="${PBOX_TEAM_ID:-}"
xcodegen generate --quiet
if [ $DEV -eq 1 ]; then
  SIGN_ARGS=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
else
  # 正式包:与宝盒同一开发团队签名(壳按自身团队号校验模块签名)
  [ -n "$PBOX_TEAM_ID" ] || { echo "❌ 正式包需要 PBOX_TEAM_ID(见 Tools/signing.example.sh)"; exit 1; }
  SIGN_ARGS=(DEVELOPMENT_TEAM="$PBOX_TEAM_ID" CODE_SIGN_IDENTITY="${PBOX_SIGN_IDENTITY:-Developer ID Application}")
fi
mkdir -p build
if ! xcodebuild -project Baohe.xcodeproj -scheme Baohe -configuration Release -derivedDataPath build/ModuleDerived \
  -destination 'generic/platform=macOS' ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} build >build/module-$ID.log 2>&1; then
  grep -E "error:" build/module-$ID.log | sort -u
  echo "❌ 编译失败(build/module-$ID.log)"
  exit 1
fi
PROD=build/ModuleDerived/Build/Products/Release
UI="$PROD/PBoxMod_$ID.bundle"
EXE="$PROD/pbox-mod-$ID"
[ -d "$UI" ] && [ -x "$EXE" ] || { echo "❌ 缺少产物 $UI / $EXE"; exit 1; }
for f in "$UI/Contents/MacOS/PBoxMod_$ID" "$EXE"; do
  archs=$(lipo -archs "$f")
  [[ "$archs" == *x86_64* && "$archs" == *arm64* ]] || { echo "❌ 不是通用二进制:$f ($archs)"; exit 1; }
done

STAGE="build/stage/$ID"
rm -rf "$STAGE"
mkdir -p "$STAGE/UI" "$STAGE/bin"
python3 - "$MANIFEST" "$STAGE/module.json" "$DEV" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
m.pop("dev", None)
if sys.argv[3] == "1":
    m["dev"] = True
json.dump(m, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
PY
ditto "$UI" "$STAGE/UI/PBoxMod_$ID.bundle"
ditto "$EXE" "$STAGE/bin/pbox-mod-$ID"

if [ $DEV -eq 0 ]; then
  codesign --verify --strict "$STAGE/UI/PBoxMod_$ID.bundle"
  codesign --verify --strict "$STAGE/bin/pbox-mod-$ID"
  (cd Packages && swift build --product pboxsign -c release >/dev/null)
  Packages/.build/release/pboxsign sign "$STAGE" --key "$KEY"
fi

OUT_DIR="dist/modules"
mkdir -p "$OUT_DIR"
SUFFIX=""
if [ $DEV -eq 1 ]; then SUFFIX="-dev"; fi
OUT="$OUT_DIR/$ID-$VERSION$SUFFIX.pboxmod"
rm -f "$OUT"
ditto -c -k --norsrc "$STAGE" "$OUT"

# 解开成品再验一遍(验的是用户实际下载到的东西)
CHECK=$(mktemp -d)
ditto -x -k "$OUT" "$CHECK"
(cd Packages && swift build --product pboxsign -c release >/dev/null)
Packages/.build/release/pboxsign verify "$CHECK"
rm -rf "$CHECK"
echo "✅ $OUT ($(du -h "$OUT" | cut -f1))"
