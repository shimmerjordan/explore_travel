#!/usr/bin/env python3
"""给网页版做一份小的像素字体：assets/fonts/FusionPixelZh.ttf → web/fonts/PixelZh.woff2。

原字体 7 MB、三万六千多个字，网页要先把它整个下完才能画出第一屏。这里只留 GB2312 的
六千多个汉字、源码里出现过的字和常用符号，约 270 KB；剩下的生僻字由网页自己按需去取
Noto Sans SC 的小分片（见 web-front/scripts/pack-web.mjs）。

换了原字体、或者界面上用到了 GB2312 以外的字才需要重跑：

    pip install fonttools brotli
    python3 tool/web_font.py
"""

import pathlib

from fontTools import subset

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "assets/fonts/FusionPixelZh.ttf"
OUT = ROOT / "web/fonts/PixelZh.woff2"

# 拉丁字母与标点、箭头与数学符号、制表与几何图形、中文标点、全角字符
RANGES = [(0x20, 0x17F), (0x2000, 0x206F), (0x2190, 0x21FF), (0x2500, 0x25FF),
          (0x3000, 0x301F), (0xFF00, 0xFFEF)]


def wanted():
    chars = {c for a, b in RANGES for c in range(a, b + 1)}
    for hi in range(0xB0, 0xF8):
        for lo in range(0xA1, 0xFF):
            try:
                chars.add(ord(bytes((hi, lo)).decode("gb2312")))
            except UnicodeDecodeError:
                pass  # 这个格子是空的
    for f in (ROOT / "lib").rglob("*.dart"):
        chars.update(map(ord, f.read_text(encoding="utf-8")))
    return chars


def main():
    options = subset.Options()
    options.flavor = "woff2"
    options.hinting = False
    font = subset.load_font(str(SRC), options)
    have = set(font.getBestCmap())
    sub = subset.Subsetter(options)
    sub.populate(unicodes=wanted() & have)
    sub.subset(font)
    OUT.parent.mkdir(exist_ok=True)
    subset.save_font(font, str(OUT), options)
    print(f"{OUT.relative_to(ROOT)}: {len(font.getBestCmap())} 个字，{OUT.stat().st_size} 字节")


if __name__ == "__main__":
    main()
