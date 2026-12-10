#!/bin/bash
# 视觉回归对照册(计划 P5):同一套自检截图浅色/深色各跑一遍,生成并排对照页。
# 若 Tests/VisualRef/<同名>.png 存在(0.4.8 同场景截图),作为第一列参照。
#
#   bash Tools/gallery.sh            # 用已编好的 Debug 版
#   open build/gallery/index.html
#
# 注意:「宝盒 Dev」是单实例,运行期间别开着别的 Dev 实例。
set -euo pipefail
cd "$(dirname "$0")/.."
APP="build/DerivedData/Build/Products/Debug/宝盒 Dev.app"
OUT="build/gallery"
MODS="${PBOX_GALLERY_MODULES:-calendar,battery,sysmon,clipboard,screenshot,shelf,lanshare,pomodoro,vibeusage,note}"
[ -d "$APP" ] || { echo "先编译:bash Tools/dev.sh --no-run"; exit 1; }
rm -rf "$OUT"; mkdir -p "$OUT"

for ap in light dark; do
  while pgrep -f "宝盒 Dev.app/Contents/MacOS/pbox" >/dev/null; do sleep 2; done
  mkdir -p "$OUT/$ap"
  open -n --env PBOX_SELFTEST="$PWD/$OUT/$ap" --env PBOX_SELFTEST_APPEARANCE=$ap --env PBOX_SELFTEST_MODULES="$MODS" "$APP"
  for _ in $(seq 1 240); do [ -f "$OUT/$ap/report.json" ] && break; sleep 1; done
  [ -f "$OUT/$ap/report.json" ] || { echo "❌ $ap 自检没有产出 report.json"; exit 1; }
  python3 -c "import json,sys;r=json.load(open('$OUT/$ap/report.json'));f=r.get('failures',[]);print('$ap failures:',f)"
done

python3 - "$OUT" <<'PY'
import os, sys, html
out = sys.argv[1]
ref = "Tests/VisualRef"
names = sorted(set(os.listdir(f"{out}/light")) | set(os.listdir(f"{out}/dark")))
names = [n for n in names if n.endswith(".png")]
groups = [("面板", "panel"), ("向导", "onboarding"), ("更新", "update"), ("布局器", "placement"), ("设置", "pane-"), ("设置窗", "settings"),
          ("模块卡片", "module-"), ("截图", "shot-"), ("笔记", "note"), ("其他", "")]
def grp(n):
    for g, p in groups:
        if p and n.startswith(p): return g
    return "其他"
rows = []
for g, _ in groups:
    items = [n for n in names if grp(n) == g]
    if not items: continue
    rows.append(f"<h2>{g}</h2>")
    for n in items:
        cells = []
        if os.path.exists(f"{ref}/{n}"):
            cells.append(f'<figure><figcaption>0.4.8 参照</figcaption><img src="../../{ref}/{n}"></figure>')
        for ap in ("light", "dark"):
            if os.path.exists(f"{out}/{ap}/{n}"):
                cells.append(f'<figure><figcaption>{"浅色" if ap=="light" else "深色"}</figcaption><img src="{ap}/{n}"></figure>')
        rows.append(f'<section><h3>{html.escape(n)}</h3><div class="row">{"".join(cells)}</div></section>')
page = f"""<!doctype html><meta charset="utf-8"><title>宝盒原生版 · 视觉对照册</title>
<style>
body{{font:13px -apple-system,system-ui;margin:24px 32px;background:#f5f5f7;color:#1d1d1f}}
h1{{font-size:22px}} h2{{margin-top:34px;border-bottom:1px solid #ddd;padding-bottom:6px}} h3{{font-size:12px;color:#86868b;font-weight:600}}
.row{{display:flex;gap:16px;align-items:flex-start;overflow-x:auto}} figure{{margin:0}} figcaption{{font-size:11px;color:#86868b;margin-bottom:4px}}
img{{max-width:460px;max-height:640px;border-radius:10px;box-shadow:0 4px 18px rgba(0,0,0,.12);background:#fff}}
@media (prefers-color-scheme: dark){{body{{background:#1c1c1e;color:#f5f5f7}} h2{{border-color:#333}}}}
</style>
<h1>宝盒原生版 · 视觉对照册</h1>
<p>逐页过目:与 0.4.8 一样或更好就算过。参照图放到 <code>Tests/VisualRef/&lt;同名&gt;.png</code> 会自动出现在第一列。</p>
{''.join(rows)}"""
open(f"{out}/index.html", "w").write(page)
print(f"✅ {out}/index.html({len(names)} 张)")
PY
