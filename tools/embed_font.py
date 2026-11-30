"""index.html에 쓰인 글자만 뽑아 Pretendard를 파일 안에 넣는다. 문구 수정 후 다시 실행.
사용: python tools/embed_font.py   (필요: pip install fonttools brotli)"""
import base64, io, re
from pathlib import Path
from fontTools import subset
from fontTools.ttLib import TTFont

ROOT = Path(__file__).resolve().parent.parent
HTML = ROOT / "index.html"
SRC = Path(__file__).resolve().parent / "PretendardVariable.woff2"
START, END = "/*FONT-EMBED-START*/", "/*FONT-EMBED-END*/"

html = HTML.read_text(encoding="utf-8")
body = re.sub(re.escape(START) + ".*?" + re.escape(END), START + END, html, flags=re.S)
chars = set(body) | {chr(c) for c in range(32, 127)} | set("·—–“”‘’…→←")

font = TTFont(SRC)
opts = subset.Options()
opts.flavor = "woff2"
opts.layout_features = ["*"]
sub = subset.Subsetter(opts)
sub.populate(text="".join(chars))
sub.subset(font)
buf = io.BytesIO()
font.flavor = "woff2"
font.save(buf)
b64 = base64.b64encode(buf.getvalue()).decode()

face = ('@font-face{font-family:"Pretendard Embed";font-weight:45 920;font-display:swap;'
        f'src:url(data:font/woff2;base64,{b64}) format("woff2")}}')
HTML.write_text(body.replace(START + END, START + face + END), encoding="utf-8")
print(f"{len(chars)}자, {len(buf.getvalue()) // 1024}KB 넣음")
