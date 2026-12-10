#!/bin/bash
# 新建模块:从 Examples/hello 复制到 Modules/<id>,全部改名,并注册进 project.yml。
#   bash Tools/new_module.sh <id> ["显示名"]
# id:小写字母开头,只含小写字母和数字(会拼进 Swift 模块名 PBoxMod_<id>)。
# 生成后 bash Tools/dev.sh 即可在「宝盒 Dev」里看到。默认不内置进正式 App(见 docs/module-dev.md)。
set -euo pipefail
cd "$(dirname "$0")/.."

ID="${1:?用法:new_module.sh <id> [显示名]}"
NAME="${2:-$ID}"
[[ "$ID" =~ ^[a-z][a-z0-9]{0,63}$ ]] || { echo "❌ id 只能是小写字母开头的小写字母/数字:$ID"; exit 1; }
[ -e "Modules/$ID" ] || [ -e "Examples/$ID" ] && { echo "❌ 已存在:Modules/$ID 或 Examples/$ID"; exit 1; }
grep -q "^  PBoxMod_$ID:" project.yml && { echo "❌ project.yml 里已有 PBoxMod_$ID"; exit 1; }

cp -R Examples/hello "Modules/$ID"
# 改名:清单字段、RPC 方法前缀、设置键、托盘 mode、产物名;注释里的 hello 一并替换
find "Modules/$ID" -type f \( -name '*.swift' -o -name '*.json' \) -print0 | xargs -0 perl -pi -e "
  s/PBoxMod_hello/PBoxMod_$ID/g; s/pbox-mod-hello/pbox-mod-$ID/g;
  s/\"hello\\./\"$ID./g; s/\"hello\"/\"$ID\"/g; s/moduleSettings\\.hello/moduleSettings.$ID/g;
  s/(?<![.\\w])hello\\b/$ID/g"   # 前面是 . 的不换:ctx.hello 是运行时握手信息,不是模块名
python3 - "Modules/$ID/module.json" "$NAME" <<'PY'
import json, sys
p, name = sys.argv[1], sys.argv[2]
m = json.load(open(p))
m.update(name=name, hint="", category="", description="")
json.dump(m, open(p, "w"), ensure_ascii=False, indent=2)
open(p, "a").write("\n")
PY

python3 - "$ID" <<'PY'
import sys
mid = sys.argv[1]
p = "project.yml"
s = open(p).read()
targets = (f"  PBoxMod_{mid}:\n    templates: [ModuleUI]\n    templateAttributes: {{ moduleId: {mid} }}\n"
           f"  pbox-mod-{mid}:\n    templates: [ModuleCore]\n    templateAttributes: {{ moduleId: {mid} }}\n")
marker = "  # 示例模块(Examples/hello"
assert marker in s, "project.yml 里找不到示例模块标记"
s = s.replace(marker, targets + marker, 1)
anchor = "        pbox-mod-hello: all\n"
assert anchor in s, "project.yml scheme 里找不到 pbox-mod-hello"
s = s.replace(anchor, anchor + f"        PBoxMod_{mid}: all\n        pbox-mod-{mid}: all\n", 1)
open(p, "w").write(s)
PY

echo "✅ 已创建 Modules/$ID,并注册进 project.yml"
echo "   下一步:bash Tools/dev.sh"
echo "   想内置进正式 App:在 project.yml 的 Baohe target 依赖里照其他模块加 PBoxMod_$ID / pbox-mod-$ID 两项"
