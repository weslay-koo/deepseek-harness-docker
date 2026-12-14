#!/bin/sh
# Office CJK 冒烟:DOCX/PPTX -> PDF(镜像内置的 LibreOffice 引擎)-> 提取文字并断言含中文。
# 用于 Dockerfile 构建期(以运行用户)与 CI smoke。不调用模型。
set -eu
dir="${OFFICE_SMOKE_DIR:-/tmp/office-smoke}"
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$dir"
python3 "$here/office-smoke.py" "$dir" >/dev/null
node --input-type=module - "$dir" <<'NODE'
// 按包名从依赖它的 DSH 工作区包解析,不写 .pnpm 存储路径:那条路径带依赖版本号(libreoffice-kit@0.2.4),
// DSH 升级后版本变化(0.3.0-rc.1 为 0.2.5),写死路径会让构建期的这一步失败。
// createRequire 只用来把包名解析成路径;加载用动态 import,这样 CommonJS 与 ES 模块两种包都能用。
import { createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'
import { existsSync } from 'node:fs'
const candidates = [
  '/opt/dsh/packages/document/office-kit',
  '/opt/dsh/packages/bundle/web-app',
  '/opt/dsh/packages/experimental/app-cast',
  '/opt/dsh/packages/experimental/frame-forwarding',
]
const base = candidates.find((dir) => existsSync(`${dir}/node_modules/@deepseek-ai/libreoffice-kit/package.json`))
if (!base) throw new Error('@deepseek-ai/libreoffice-kit not found under any DSH workspace package that depends on it')
const libreofficeKit = await import(pathToFileURL(createRequire(`${base}/package.json`).resolve('@deepseek-ai/libreoffice-kit')).href)
const createConverter = libreofficeKit.createConverter ?? libreofficeKit.default?.createConverter
const dir = process.argv[2]
const conv = await createConverter({ timeoutMs: 240_000 })
try {
  for (const name of ['zh.docx', 'zh.pptx']) {
    const r = await conv.render({ inputPath: `${dir}/${name}`, outputPath: `${dir}/${name}.pdf` })
    if (!(r.pageCount >= 1)) throw new Error(`${name}: no pages`)
  }
} finally { await conv.dispose() }
NODE
python3 - "$dir" <<'PY'
import sys, re
import pypdfium2 as pdfium
d = sys.argv[1]; bad = []
for name in ("zh.docx.pdf", "zh.pptx.pdf"):
    pdf = pdfium.PdfDocument(f"{d}/{name}")
    text = "".join(pdf[i].get_textpage().get_text_range() for i in range(len(pdf)))
    cjk = re.findall(r"[\u4e00-\u9fff]+", text)
    print(f"{name}: pages={len(pdf)} cjk_runs={len(cjk)} sample={cjk[:3]}")
    if not cjk: bad.append(name)
if bad: raise SystemExit(f"no CJK text extracted from {bad} (fonts missing?)")
PY
pdfinfo "$dir/zh.docx.pdf" | grep -q '^Pages:'
pdftoppm -png -r 30 -f 1 -l 1 "$dir/zh.docx.pdf" "$dir/page"
[ -s "$dir/page-1.png" ] || [ -s "$dir/page-01.png" ] || { echo "pdftoppm produced no PNG"; exit 1; }
echo "office-smoke passed"
