// 论文阅读 PDF 提取冒烟:用 @dsh-local/paper-search 自己的 extractPdfWithPython 对夹具 PDF 做真实提取,并验证错误分类。
// 用于 Dockerfile 构建期(以运行用户执行)与 CI smoke。只读 PDF,创建并清理插件自己的临时脚本,不调用模型,不写论文库。
// 用法: PLUGIN_DIR=<插件目录> PDF_FILE=file:///path/smoke-paper.pdf [PDF_SMOKE_DIR=<可写临时目录>] node pdf-smoke.mjs
import { pathToFileURL } from 'node:url'
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const pluginDir = process.env.PLUGIN_DIR
const pdfFile = process.env.PDF_FILE
if (!pluginDir || !pdfFile) { console.error('PLUGIN_DIR and PDF_FILE are required'); process.exit(2) }
const { extractPdfWithPython } = await import(pathToFileURL(join(pluginDir, 'lib', 'reading', 'extract.js')))

let failed = 0
const check = (ok, label, detail = '') => { console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail ? ` — ${detail}` : ''}`); if (!ok) failed += 1 }
const expectCode = async (label, code, run) => {
  try { await run(); check(false, label, 'no error thrown') } catch (e) { check(e?.code === code, label, `code=${e?.code} ${String(e?.message ?? e).split('\n')[0].slice(0, 100)}`) }
}

// 1) 真实提取
const t0 = Date.now()
const { markdown } = await extractPdfWithPython(pdfFile)
const elapsed = Date.now() - t0
check(markdown.trim().length > 50, 'extraction non-empty', `${markdown.length} chars, ${elapsed} ms`)
check(/Smoke Paper: A Minimal Fixture/.test(markdown), 'title found')
check(/Second page body/.test(markdown), 'second page found')
check(/protocol continues/.test(markdown), 'line-end hyphenation joined')
check(elapsed < 120000, 'within the plugin 120 s timeout')

// 2) 错误分类(不再是统一的“请安装 pdfplumber”)
const scratch = process.env.PDF_SMOKE_DIR ?? mkdtempSync(join(tmpdir(), 'pdf-smoke-'))
const dir = mkdtempSync(join(scratch, 'case-'))
writeFileSync(join(dir, 'corrupt.pdf'), `%PDF-1.4\n%${'garbage'.repeat(200)}\n`)
writeFileSync(join(dir, 'empty.pdf'), '')
writeFileSync(join(dir, 'notes.pdf'), 'this is not a pdf at all')
await expectCode('missing file -> PDF_FILE_NOT_FOUND', 'PDF_FILE_NOT_FOUND', () => extractPdfWithPython('file:///nonexistent/x.pdf'))
await expectCode('corrupt pdf -> PDF_PARSE_FAILED', 'PDF_PARSE_FAILED', () => extractPdfWithPython(`file://${join(dir, 'corrupt.pdf')}`))
await expectCode('empty file -> PDF_PARSE_FAILED', 'PDF_PARSE_FAILED', () => extractPdfWithPython(`file://${join(dir, 'empty.pdf')}`))
await expectCode('non-pdf content -> PDF_PARSE_FAILED', 'PDF_PARSE_FAILED', () => extractPdfWithPython(`file://${join(dir, 'notes.pdf')}`))
rmSync(dir, { recursive: true, force: true })

console.log(failed === 0 ? `pdf-smoke passed (${elapsed} ms)` : `pdf-smoke FAILED (${failed} checks)`)
process.exit(failed === 0 ? 0 : 1)
