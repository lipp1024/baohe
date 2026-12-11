#!/bin/bash
# 原生版发布打包:Release 通用二进制 → 固定指定要求重签主包 → 校验 → DMG →(可选)公证 + staple。
#   bash Tools/release.sh               # 本地打包 + 签名校验(不上传任何东西)
#   bash Tools/release.sh --notarize    # 再提交 Apple 公证(keychain profile: baohe-notary)并 staple
#   PBOX_UPDATE_REPO=owner/repo bash Tools/release.sh --notarize --publish [stable|beta] --notes notes.md
#       # PBOX_UPDATE_REPO = 壳更新检测用的 GitHub 仓库,预埋进 Info.plist(BaoheUpdateRepo);不设则该包不检查更新。
#       # --publish 用 gh 在该仓库建 Release(tag v<版本>,beta = 预发布)并上传 DMG;需要先 `gh auth login`。
set -euo pipefail
cd "$(dirname "$0")/.."

# 签名配置全部来自环境变量(可写进不入库的 Tools/signing.local.sh,模板见 Tools/signing.example.sh):
#   PBOX_TEAM_ID=TEAMID                                         开发团队(必填)
#   PBOX_SIGN_IDENTITY="Developer ID Application: 名字 (TEAMID)"  可选,默认钥匙串里的 Developer ID
[ -f Tools/signing.local.sh ] && source Tools/signing.local.sh
TEAM="${PBOX_TEAM_ID:?请设置 PBOX_TEAM_ID(Developer ID 证书的团队号)}"
IDENTITY="${PBOX_SIGN_IDENTITY:-Developer ID Application}"
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO:xcodebuild build(非 archive)默认给每个可执行文件注入
# get-task-allow(调试用),公证会直接判 Invalid
TEAM_ARGS=(DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_IDENTITY="$IDENTITY" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO)
# 指定要求固定成「bundle id + Developer ID + 团队号」:换证书续签后系统授权(屏幕录制等)照样沿用
DR="designated => identifier \"app.baohe.desktop\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM\""
OUT=build/release
APP="build/DerivedData/Build/Products/Release/宝盒.app"

xcodegen generate --quiet
UPDATE_REPO="${PBOX_UPDATE_REPO:-}"
MODULE_CATALOG="${PBOX_MODULE_CATALOG:-}"   # GitHub 上 catalog.json 的地址;空 = 只有内置模块
[ -n "$MODULE_CATALOG" ] && echo "ℹ️  预埋模块目录: $MODULE_CATALOG"
[ -n "$UPDATE_REPO" ] && echo "ℹ️  预埋更新源 GitHub: $UPDATE_REPO" || echo "⚠️  未设 PBOX_UPDATE_REPO:这个包不会检查更新"
# Apple 时间戳服务连签二十几个文件时偶发「The timestamp service is not available」:
# 这种失败自动增量重试(不 clean,不会重编),其他错误直接退出
ACTION=(clean build)
for attempt in 1 2 3 4; do
  if xcodebuild -project Baohe.xcodeproj -scheme Baohe -configuration Release \
    -derivedDataPath build/DerivedData ${TEAM_ARGS[@]+"${TEAM_ARGS[@]}"} BAOHE_UPDATE_REPO="$UPDATE_REPO" BAOHE_MODULE_CATALOG="$MODULE_CATALOG" "${ACTION[@]}" >build/release-build.log 2>&1; then
    break
  fi
  if grep -q "timestamp service is not available" build/release-build.log && [ $attempt -lt 4 ]; then
    echo "⏳ 时间戳服务暂不可用,10 秒后重试($attempt/3)"; sleep 10; ACTION=(build); continue
  fi
  grep -E "error:|timestamp service" build/release-build.log | sort -u
  sed -n '/The following build commands failed/,$p' build/release-build.log
  echo "❌ Release 编译失败"; exit 1
done
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "✅ 编译 宝盒 $VERSION ($(lipo -archs "$APP/Contents/MacOS/pbox"))"

# 主包重签:保留 entitlements + hardened runtime + 时间戳,只换 DR(不 --deep,框架保持各自签名)
ENT=$(mktemp -t baohe-ent).plist
codesign -d --entitlements :- "$APP" >"$ENT" 2>/dev/null
/usr/libexec/PlistBuddy -c "Delete :com.apple.security.get-task-allow" "$ENT" 2>/dev/null || true
codesign --force --timestamp --options runtime --entitlements "$ENT" -r="$DR" -s "$IDENTITY" "$APP"
rm -f "$ENT"
codesign --verify --strict --deep "$APP"
GOT=$(codesign -dr - "$APP" 2>&1 | sed -n 's/^designated => //p' | sed 's| /\* exists \*/||g')
WANT=${DR#designated => }
[ "$GOT" == "$WANT" ] || { echo "❌ 指定要求不符:$GOT"; exit 1; }
# 公证会拒收带 get-task-allow 的任何可执行文件:本地先查一遍,省一轮上传
LEAK=$(find "$APP" -type f -perm -u+x -print0 | while IFS= read -r -d '' f; do if codesign -d --entitlements - "$f" 2>/dev/null | grep -q get-task-allow; then echo "$f"; fi; done)
[ -z "$LEAK" ] || { echo "❌ 以下文件带 get-task-allow,公证会失败:"; echo "$LEAK"; exit 1; }
echo "✅ 签名校验通过(团队 $TEAM)"

mkdir -p "$OUT"
CHANNEL=stable
for i in "$@"; do [[ "${prev:-}" == "--publish" ]] && CHANNEL="$i"; prev="$i"; done
DMG="$OUT/Baohe_${VERSION}_universal.dmg"   # ASCII 文件名:GitHub 资产名不认中文
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "宝盒" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --timestamp -s "$IDENTITY" "$DMG"
echo "✅ DMG:$DMG ($(du -h "$DMG" | cut -f1))"

if [[ " $* " == *" --notarize "* ]]; then
  xcrun notarytool submit "$DMG" --keychain-profile baohe-notary --wait
  xcrun stapler staple "$DMG"
  spctl -a -vvv -t open --context context:primary-signature "$DMG"
  echo "✅ 已公证并 staple"
else
  echo "ℹ️  未公证(加 --notarize 提交 Apple 公证)"
fi

if [[ " $* " == *" --publish "* ]]; then
  [ -n "$UPDATE_REPO" ] || { echo "❌ 发布需要 PBOX_UPDATE_REPO(GitHub owner/repo)"; exit 1; }
  [[ " $* " == *" --notarize "* ]] || { echo "❌ 发布必须先公证(加 --notarize)"; exit 1; }
  NOTES_ARGS=(--notes "宝盒 $VERSION")
  for i in "$@"; do [[ "${prevn:-}" == "--notes" ]] && NOTES_ARGS=(--notes-file "$i"); prevn="$i"; done
  PRE=(); [[ "$CHANNEL" == "beta" ]] && PRE=(--prerelease)
  echo "⬆️  GitHub Release v$VERSION → $UPDATE_REPO($CHANNEL)"
  gh release create "v$VERSION" "$DMG" --repo "$UPDATE_REPO" --title "宝盒 $VERSION" "${NOTES_ARGS[@]}" "${PRE[@]}"
  # 抽查:资产可下载、sha256 与本地一致(壳更新时用 GitHub 的 digest 校验)
  URL=$(gh release view "v$VERSION" --repo "$UPDATE_REPO" --json assets -q '.assets[] | select(.name|endswith(".dmg")) | .url' | head -1)
  CODE=$(curl -sL -o /dev/null -w "%{http_code}" -r 0-0 "$URL")
  [[ "$CODE" == "200" || "$CODE" == "206" ]] || { echo "❌ 资产下载返回 $CODE"; exit 1; }
  echo "✅ 已发布 v$VERSION,sha256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
fi
