# Office 冒烟夹具:用 python-docx / python-pptx / openpyxl 各生成一个含中文的文件,再用各自的库重新打开。
# 用法: python3 office-smoke.py <输出目录>
import os, sys
from docx import Document
from docx.shared import Pt
from pptx import Presentation
from openpyxl import Workbook, load_workbook

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
ZH = "中文段落：深度学习模型在容器内转换测试"

d = Document()
r = d.add_paragraph().add_run(ZH)
r.font.name = "Microsoft YaHei"
r.font.size = Pt(14)
d.add_paragraph("Latin text in Arial 12345").runs[0].font.name = "Arial"
d.save(f"{out}/zh.docx")
Document(f"{out}/zh.docx")

p = Presentation()
s = p.slides.add_slide(p.slide_layouts[0])
s.shapes.title.text = "中文标题：季度总结"
s.placeholders[1].text = "副标题：文档转换冒烟"
p.save(f"{out}/zh.pptx")
Presentation(f"{out}/zh.pptx")

w = Workbook()
ws = w.active
ws["A1"] = "中文单元格：销售额"
ws["B1"] = 12345
w.save(f"{out}/zh.xlsx")
load_workbook(f"{out}/zh.xlsx")
print("generated+reopened ok:", sorted(os.listdir(out)))
