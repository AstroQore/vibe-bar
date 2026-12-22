from pathlib import Path
from collections import Counter
from html import escape
import json
import re
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parent
categories = dict(navigation="导航", actions="操作", status="状态", quota="额度概念",
                  usage="用量概念", devices="设备类型", sessions="会话内容",
                  account="账号与订阅", menubar="菜单栏")
items = json.loads((root / "manifest.json").read_text())
files = {p.relative_to(root).as_posix() for p in root.rglob("*.svg")}
assert files == {i["file"] for i in items}
assert len(files) == len(items) == len({i["name"] for i in items})
counts = Counter(i["category"] for i in items)
assert set(counts) == set(categories)
print("manifest <-> SVG:", len(files), "unique", dict(counts))
ns = "{http://www.w3.org/2000/svg}"
cards = {c: [] for c in categories}
sizes = Counter()
for i in items:
    c, n, f = i["category"], i["name"], i["file"]
    assert all(i[k] for k in ("zh", "en", "keywords", "usage"))
    assert re.fullmatch("[a-z][a-z0-9]*(-[a-z0-9]+)*", n) and f == f"{c}/{n}.svg", f
    size = int(n.split("-")[-1]) if c == "menubar" else 24
    assert size in ((16, 18) if c == "menubar" else (24,))
    sizes[size] += 1
    source = (root / f).read_text().strip()
    svg = ET.fromstring(source)
    assert svg.tag == ns+"svg" and len(svg) and svg.attrib == {
        "width":str(size), "height":str(size), "viewBox":f"0 0 {size} {size}",
        "fill":"none", "stroke":"currentColor", "stroke-linecap":"round",
        "stroke-linejoin":"round", "stroke-width":"1.75" if size == 24 else "2"}, f
    for node in svg:
        attrs = dict(node.attrib)
        if "fill" in attrs:
            assert attrs.pop("fill") == "currentColor" and attrs.pop("stroke") == "none"
        shape = {ns+"path":{"d"}, ns+"circle":{"cx","cy","r"},
                 ns+"rect":{"x","y","width","height","rx"}}
        assert not len(node) and attrs.keys() == shape[node.tag], f
        assert all(re.fullmatch(r"[MQLHVCAZ0-9. -]+", v) for v in attrs.values()), f
    assert "<!" not in source and "<?" not in source
    cards[c].append(f'<li title="{escape(i["usage"])}">{source}<b>{escape(i["zh"])}</b><code>{n}</code></li>')
print("XML, dimensions, round strokes, currentColor, shape allowlist: PASS", dict(sizes))
print("embedded images: 0 / external references: 0")
page = """<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>Vibe Bar · 界面图标</title>
<style>
*{box-sizing:border-box}body{margin:0;color:#20303c;background:#f6f8f9;font:14px system-ui}
header,section{padding:28px 5vw}header{display:flex;align-items:center;gap:20px;flex-wrap:wrap}
h1{font-size:19px;margin:0 auto 0 0}a{color:inherit;text-underline-offset:5px}
.dark{background:#171d23;color:#dde5eb}h2{font-size:27px;margin:0}
h3{margin:36px 0 12px;font-weight:550}small{font:12px ui-monospace,monospace;opacity:.7}
ul{display:grid;grid-template-columns:repeat(auto-fit,minmax(138px,1fr));padding:0;margin:0;border-top:1px solid #81909f55}
li{list-style:none;text-align:center;padding:22px 0 16px;border-bottom:1px solid #81909f33}
svg{display:block;margin:0 auto 12px}b{display:block;font-weight:500;font-size:13px}
code{display:block;font-size:11px;opacity:.74;margin-top:5px}
body:has(input:checked) svg[width="24"]{width:16px;height:16px;margin-bottom:20px}
</style></head><body><header><h1>Vibe Bar / 界面图标</h1>
<label><input type="checkbox"/> 常规图标缩至 16px</label>
<a href="#light">浅色</a><a href="#dark">深色</a></header>
"""
for theme, title in [("light","浅色"),("dark","深色")]:
    page += f'<section id="{theme}" class="{theme}"><h2>{title} · {len(items)}</h2>'
    for c, group in cards.items():
        page += f'<h3>{categories[c]} <small>{c} / {len(group)}</small></h3><ul>' + "\n".join(group) + "</ul>"
    page += '</section>'
page += '</body></html>\n'
preview = root / "preview.html"
if "--build" in sys.argv:
    preview.write_text(page)
assert preview.read_text() == page, "rebuild with --build"
doc = ET.fromstring(page)
for section in doc.findall("./body/section"):
    assert len(list(section.iter(ns+"svg"))) == len(items)
assert "url(" not in page and "src=" not in page and "@import" not in page
print(f"offline HTML: light {len(items)} + dark {len(items)} inline SVG, exact source match PASS")

