#!/usr/bin/env python3
"""Makes the font faces of tests/fixtures/fonts/ once: small subsets of the packs the plugin fetches
(Noto Sans CJK SC, Noto Color Emoji, Noto Sans Devanagari), so the tests of the SVG engine draw characters
that no machine of the tests has a face for, without a download in a test.

The files are SIL Open Font License 1.1 faces cut down to the characters below (the licence of each is beside
them). Run it with fontTools (a virtual environment of its own, never the system's Python):

    python3 -m venv $ENV/fonts-venv && $ENV/fonts-venv/bin/pip install fonttools brotli
    $ENV/fonts-venv/bin/python tests/lib/outputs/make_font_subsets.py SOURCES

SOURCES is the folder that holds the pinned originals (the files of the table in
lua/jupynvim/notebook/image_fonts.lua). The output is the same for the same originals.
"""
import os
import sys

from fontTools import subset

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.normpath(os.path.join(HERE, "..", "..", "fixtures", "fonts"))

CJK = "日本語中文字漢あいうえおカタカナ한국어"
EMOJI = [0x1F600, 0x1F680, 0x2764]
DEVANAGARI = "नमस्ते हिन्दी"

# (original, subset, characters)
FACES = [
    ("NotoSansCJKsc-Regular.otf", "NotoSansCJKsc-Subset.otf", CJK),
    ("NotoColorEmoji.ttf", "NotoColorEmoji-Subset.ttf", "".join(chr(c) for c in EMOJI)),
    ("NotoSansDevanagari-Regular.ttf", "NotoSansDevanagari-Subset.ttf", DEVANAGARI),
]


def main(src):
    os.makedirs(OUT, exist_ok=True)
    for original, name, text in FACES:
        opts = subset.Options()
        opts.layout_features = ["*"]
        opts.glyph_names = False
        opts.notdef_outline = True
        opts.name_IDs = ["*"]
        opts.name_languages = ["*"]
        opts.hinting = False
        font = subset.load_font(os.path.join(src, original), opts)
        sub = subset.Subsetter(opts)
        sub.populate(text=text)
        sub.subset(font)
        subset.save_font(font, os.path.join(OUT, name), opts)
        print(name, os.path.getsize(os.path.join(OUT, name)))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
