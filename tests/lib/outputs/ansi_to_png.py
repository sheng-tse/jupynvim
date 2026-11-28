#!/usr/bin/env python3
"""Draws the half-block rows of a golden of the text mode (tests/fixtures/images/text_golden.ansi) as a PNG: each cell
is two pixels, the upper in the foreground colour and the lower in the background colour, magnified so a person can
look at the picture the golden holds.

    python3 -I -B tests/lib/outputs/ansi_to_png.py tests/fixtures/images/text_golden.ansi OUT.png [SCALE]
"""
import re
import sys

from PIL import Image


def main(src, out, scale=8):
    rows = []
    for line in open(src, encoding="utf-8").read().split("\n"):
        cells = re.findall(r"\x1b\[38;2;(\d+);(\d+);(\d+)m\x1b\[48;2;(\d+);(\d+);(\d+)m▀", line)
        if cells:
            rows.append([tuple(int(v) for v in c) for c in cells])
    if not rows:
        sys.exit("no half-block rows in " + src)
    width = max(len(r) for r in rows)
    im = Image.new("RGB", (width, 2 * len(rows)), (0, 0, 0))
    for y, row in enumerate(rows):
        for x, c in enumerate(row):
            im.putpixel((x, 2 * y), c[:3])
            im.putpixel((x, 2 * y + 1), c[3:])
    im = im.resize((width * scale, 2 * len(rows) * scale), Image.NEAREST)
    im.save(out)
    print(out, im.size)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 8)
