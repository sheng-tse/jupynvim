#!/usr/bin/env python3
"""Make the image fixtures of the image pipeline tests and their Pillow references.

  python3 tests/lib/outputs/make_image_fixtures.py [--out DIR]

Writes into tests/fixtures/images/ (or DIR): the source images the Rust tests decode
(core/native/tests/image_pipeline.rs) and, for each name in REFS, a Pillow bilinear
reference `ref_<stem>_<w>x<h>.png` of the image resized to w x h. The reference is
Pillow's antialiased bilinear resize on RGBA (Pillow resizes premultiplied), the
filter the engine uses, so the tests compare the two with SSIM.

demo.gif (60 frames, 500x320) is not made here: it is the output of the GIF cell of
examples/demo.ipynb, copied as it is, so the performance test (image_perf.rs) times a
real animation. `--check` leaves it alone.

Everything is deterministic: seeded generators, no clock, no fonts, no metadata
that varies. Running it twice gives identical bytes (the tests do not depend on
that, but `--check` does: it rebuilds into a scratch folder and compares).
"""
import argparse
import io
import math
import os
import random
import struct
import sys
import tempfile

from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_OUT = os.path.normpath(os.path.join(HERE, "..", "..", "fixtures", "images"))

# (fixture file, width, height) of each Pillow reference to make.
REFS = [
    ("plot.png", 320, 240),
    ("plot.png", 639, 479),
    ("wide.png", 600, 150),
    ("tall.png", 150, 600),
    ("alpha.png", 100, 60),
    ("photo.jpg", 120, 160),
    ("anim.gif", 240, 160),
    ("bmp24.bmp", 50, 30),
    ("still.webp", 80, 60),
    ("pal.png", 32, 24),
]

# shapes.svg is drawn here too, with Pillow, for the SVG test.
SHAPES_REFS = [(200, 120), (100, 60)]


def aa(size, draw_fn, scale=4, mode="RGBA", bg=(255, 255, 255, 255)):
    """Draw at `scale` times the size and shrink: smooth edges without fonts."""
    w, h = size
    big = Image.new(mode, (w * scale, h * scale), bg)
    d = ImageDraw.Draw(big)
    draw_fn(d, scale)
    return big.resize((w, h), Image.LANCZOS)


def plot_png():
    """A 640x480 line plot like matplotlib's default figure: white, black axes
    box, light grid, tick marks, three smooth curves."""
    W, H = 640, 480
    L, R, T, B = 80, 600, 58, 422

    def draw(d, s):
        for k in range(1, 5):
            x = L + (R - L) * k / 5
            d.line([(x * s, T * s), (x * s, B * s)], fill=(176, 176, 176, 255), width=int(0.8 * s))
            y = T + (B - T) * k / 5
            d.line([(L * s, y * s), (R * s, y * s)], fill=(176, 176, 176, 255), width=int(0.8 * s))
        d.rectangle([L * s, T * s, R * s, B * s], outline=(0, 0, 0, 255), width=int(1.6 * s))
        for k in range(0, 6):
            x = L + (R - L) * k / 5
            d.line([(x * s, B * s), (x * s, (B + 6) * s)], fill=(0, 0, 0, 255), width=int(1.2 * s))
            y = T + (B - T) * k / 5
            d.line([((L - 6) * s, y * s), (L * s, y * s)], fill=(0, 0, 0, 255), width=int(1.2 * s))
        cols = [(31, 119, 180, 255), (255, 127, 14, 255), (44, 160, 44, 255)]
        for n, col in enumerate(cols):
            pts = []
            for i in range(0, 261):
                u = i / 260
                x = L + (R - L) * u
                v = 0.5 + 0.38 * math.sin(2 * math.pi * (u * (1 + 0.5 * n) + 0.17 * n)) * (1 - 0.25 * n * u)
                y = B - (B - T) * v
                pts.append((x * s, y * s))
            d.line(pts, fill=col, width=int(2.4 * s), joint="curve")

    return aa((W, H), draw)


def wide_png():
    W, H = 1200, 300

    def draw(d, s):
        for i in range(W // 4):
            c = int(255 * i / (W // 4))
            d.rectangle([i * 4 * s, 0, (i * 4 + 4) * s, H * s], fill=(c, 90, 255 - c, 255))
        d.ellipse([500 * s, 60 * s, 700 * s, 240 * s], fill=(255, 255, 255, 255))
        d.rectangle([20 * s, 20 * s, 220 * s, 60 * s], outline=(0, 0, 0, 255), width=3 * s)

    return aa((W, H), draw, scale=2)


def tall_png():
    W, H = 300, 1200

    def draw(d, s):
        for j in range(H // 4):
            c = int(255 * j / (H // 4))
            d.rectangle([0, j * 4 * s, W * s, (j * 4 + 4) * s], fill=(255 - c, c, 120, 255))
        d.polygon([(40 * s, 100 * s), (260 * s, 100 * s), (150 * s, 400 * s)], fill=(0, 0, 0, 255))
        d.ellipse([60 * s, 700 * s, 240 * s, 880 * s], outline=(255, 255, 255, 255), width=4 * s)

    return aa((W, H), draw, scale=2)


def alpha_png():
    """200x120 RGBA: an opaque red disc with a soft blue ring, transparent corners
    and a half transparent band."""
    W, H = 200, 120
    big = Image.new("RGBA", (W * 4, H * 4), (0, 0, 0, 0))
    d = ImageDraw.Draw(big)
    d.ellipse([20 * 4, 10 * 4, 180 * 4, 110 * 4], fill=(220, 30, 30, 255))
    d.ellipse([60 * 4, 30 * 4, 140 * 4, 90 * 4], fill=(30, 60, 220, 128))
    d.rectangle([0, 50 * 4, W * 4, 70 * 4], fill=(10, 200, 10, 90))
    im = big.resize((W, H), Image.BOX)
    # exact corners: fully transparent
    px = im.load()
    for x, y in ((0, 0), (W - 1, 0), (0, H - 1), (W - 1, H - 1)):
        px[x, y] = (0, 0, 0, 0)
    return im


def gray16_png():
    """64x32 16-bit gray, value = 257 * (x + 4 * y) % 65536 so that every
    conversion to 8 bits gives (x + 4 * y) % 256."""
    W, H = 64, 32
    im = Image.new("I;16", (W, H))
    im.putdata([(257 * (x + 4 * y)) % 65536 for y in range(H) for x in range(W)])
    return im


def pal_png():
    """A 48x36 palette image, 4 colors, index 3 transparent (tRNS)."""
    W, H = 48, 36
    im = Image.new("P", (W, H), 0)
    pal = [255, 255, 255, 220, 40, 40, 40, 80, 220, 0, 0, 0] + [0, 0, 0] * 252
    im.putpalette(pal)
    d = ImageDraw.Draw(im)
    d.rectangle([4, 4, 28, 20], fill=1)
    d.ellipse([20, 14, 44, 32], fill=2)
    d.rectangle([0, 0, 8, 8], fill=3)
    im.info["transparency"] = 3
    return im


def photo_jpg_bytes():
    """A 320x240 'photo' (smooth gradients plus seeded noise) stored with EXIF
    orientation 6: shown rotated 90 degrees clockwise, 240x320."""
    rnd = random.Random(20260502)
    W, H = 320, 240
    px = []
    for y in range(H):
        for x in range(W):
            r = int(120 + 100 * math.sin(x / 41.0) * math.cos(y / 33.0)) + rnd.randrange(-6, 7)
            g = int(110 + 90 * math.sin((x + y) / 57.0)) + rnd.randrange(-6, 7)
            b = int(100 + 110 * math.cos(x / 29.0 - y / 71.0)) + rnd.randrange(-6, 7)
            px.append((max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b))))
    im = Image.new("RGB", (W, H))
    im.putdata(px)
    d = ImageDraw.Draw(im)
    d.rectangle([10, 10, 70, 50], fill=(250, 250, 250))  # a marker in the top left corner
    exif = Image.Exif()
    exif[0x0112] = 6
    out = io.BytesIO()
    im.save(out, "JPEG", quality=90, exif=exif.tobytes())
    return out.getvalue()


def anim_frames(w, h, n, seed):
    """n frames of a ball moving over a gradient, all different."""
    frames = []
    for i in range(n):
        im = Image.new("RGB", (w, h))
        d = ImageDraw.Draw(im)
        for x in range(0, w, 4):
            c = int(255 * x / w)
            d.rectangle([x, 0, x + 4, h], fill=(c, 60 + 8 * i, 255 - c))
        t = i / n
        cx = int(w * (0.1 + 0.8 * t))
        cy = int(h * (0.5 + 0.3 * math.sin(2 * math.pi * t + seed)))
        r = h // 8
        d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(255, 255, 255))
        d.rectangle([2, 2, 2 + 3 * (i + 1), 8], fill=(0, 0, 0))
        frames.append(im)
    return frames


def gif_bytes(frames, duration_ms, loop):
    out = io.BytesIO()
    kw = {"save_all": True, "append_images": frames[1:], "duration": duration_ms, "disposal": 1}
    if loop is not None:
        kw["loop"] = loop
    frames[0].save(out, "GIF", **kw)
    return out.getvalue()


def webp_still_bytes():
    im = Image.new("RGBA", (160, 120), (255, 255, 255, 255))
    d = ImageDraw.Draw(im)
    for x in range(0, 160, 4):
        d.rectangle([x, 0, x + 4, 120], fill=(int(255 * x / 160), 120, 200, 255))
    d.ellipse([50, 30, 110, 90], fill=(255, 255, 255, 255))
    d.rectangle([4, 4, 40, 20], fill=(0, 0, 0, 255))
    out = io.BytesIO()
    im.save(out, "WEBP", lossless=True)
    return out.getvalue()


def webp_anim_bytes():
    frames = [f.convert("RGBA") for f in anim_frames(160, 120, 8, 1.0)]
    out = io.BytesIO()
    frames[0].save(out, "WEBP", save_all=True, append_images=frames[1:], duration=80, loop=0, lossless=True)
    return out.getvalue()


def apng_bytes():
    frames = [f.convert("RGBA") for f in anim_frames(120, 80, 6, 2.0)]
    out = io.BytesIO()
    frames[0].save(out, "PNG", save_all=True, append_images=frames[1:], duration=100, loop=0)
    return out.getvalue()


def apng_hidden_bytes():
    """An APNG whose default image (what a viewer without animation shows) is not
    part of the animation: Pillow's `default_image`. The default image is a solid
    red field, the three animation frames are not."""
    frames = [f.convert("RGBA") for f in anim_frames(120, 80, 3, 2.5)]
    default = Image.new("RGBA", (120, 80), (200, 20, 20, 255))
    out = io.BytesIO()
    default.save(out, "PNG", save_all=True, append_images=frames, duration=100, loop=0, default_image=True)
    return out.getvalue()


def bmp24_bytes():
    W, H = 100, 60
    im = Image.new("RGB", (W, H))
    d = ImageDraw.Draw(im)
    for x in range(W):
        d.line([(x, 0), (x, H)], fill=(int(255 * x / W), 80, 255 - int(255 * x / W)))
    d.rectangle([10, 10, 40, 30], fill=(255, 255, 0))
    d.ellipse([55, 20, 90, 55], fill=(0, 0, 0))
    out = io.BytesIO()
    im.save(out, "BMP")
    return out.getvalue()


# shapes.svg: viewBox 0 0 100 60, width 75pt (= 100 px at 96 dpi), height 45pt (= 60 px).
SHAPES = [
    ("rect", (0, 0, 100, 60), (255, 255, 255)),
    ("rect", (8, 8, 48, 30), (220, 40, 40)),
    ("circle", (70, 30, 20), (40, 90, 220)),
    ("rect", (10, 38, 90, 52), (30, 160, 60)),
    ("circle", (30, 20, 9), (250, 220, 0)),
]


def shapes_svg():
    parts = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 60" width="75pt" height="45pt">']
    for kind, g, c in SHAPES:
        fill = "#%02x%02x%02x" % c
        if kind == "rect":
            x0, y0, x1, y1 = g
            parts.append('  <rect x="%g" y="%g" width="%g" height="%g" fill="%s"/>' % (x0, y0, x1 - x0, y1 - y0, fill))
        else:
            cx, cy, r = g
            parts.append('  <circle cx="%g" cy="%g" r="%g" fill="%s"/>' % (cx, cy, r, fill))
    parts.append("</svg>")
    return ("\n".join(parts) + "\n").encode()


def shapes_ref(w, h):
    """Pillow's drawing of the shapes at w x h: 8x supersampled, shrunk."""
    s = 8
    sx, sy = w * s / 100.0, h * s / 60.0
    big = Image.new("RGB", (w * s, h * s), (255, 255, 255))
    d = ImageDraw.Draw(big)
    for kind, g, c in SHAPES:
        if kind == "rect":
            x0, y0, x1, y1 = g
            d.rectangle([x0 * sx, y0 * sy, x1 * sx - 1, y1 * sy - 1], fill=c)
        else:
            cx, cy, r = g
            d.ellipse([(cx - r) * sx, (cy - r) * sy, (cx + r) * sx, (cy + r) * sy], fill=c)
    return big.resize((w, h), Image.BOX).convert("RGBA")


def text_svg():
    return (
        b'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 40" width="120" height="40">\n'
        b'  <rect width="120" height="40" fill="#f4f4f0"/>\n'
        b'  <text x="8" y="26" font-family="sans-serif" font-size="18" fill="#202020">jupynvim</text>\n'
        b"</svg>\n"
    )


def mpl_scatter_svg():
    """The shape matplotlib writes for a scatter plot: one marker in <defs> and
    5,000 <use> of it under a <g clip-path>, in an axes with ticks and a frame.
    Seeded, so the bytes never change. The tests scale it to 50,000 elements."""
    rnd = random.Random(20260511)
    out = []
    out.append('<?xml version="1.0" encoding="utf-8" standalone="no"?>')
    out.append('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 460.8 345.6" width="460.8pt" height="345.6pt">')
    out.append(' <defs>')
    out.append('  <style type="text/css">*{stroke-linejoin: round; stroke-linecap: butt}</style>')
    out.append('  <clipPath id="pa1b2c3"><rect x="57.6" y="41.472" width="334.8" height="276.48"/></clipPath>')
    out.append('  <path id="mdot" d="M 0 3 C 0.795609 3 1.55874 2.683901 2.12132 2.12132 C 2.683901 1.55874 3 0.795609 3 0 C 3 -0.795609 2.683901 -1.55874 2.12132 -2.12132 C 1.55874 -2.683901 0.795609 -3 0 -3 C -0.795609 -3 -1.55874 -2.683901 -2.12132 -2.12132 C -2.683901 -1.55874 -3 -0.795609 -3 0 C -3 0.795609 -2.683901 1.55874 -2.12132 2.12132 C -1.55874 2.683901 -0.795609 3 0 3 z" style="stroke:#1f77b4"/>')
    out.append('  <path id="mtick" d="M 0 0 L 0 3.5" style="stroke:#000000;stroke-width:0.8"/>')
    out.append(' </defs>')
    out.append(' <g id="figure_1">')
    out.append('  <g id="patch_1"><path d="M 0 345.6 L 460.8 345.6 L 460.8 0 L 0 0 z" style="fill:#ffffff"/></g>')
    out.append('  <g id="axes_1">')
    out.append('   <g id="patch_2"><path d="M 57.6 317.952 L 392.4 317.952 L 392.4 41.472 L 57.6 41.472 z" style="fill:#ffffff"/></g>')
    out.append('   <g id="PathCollection_1"><g clip-path="url(#pa1b2c3)">')
    for _ in range(5000):
        x = 57.6 + 334.8 * min(max(rnd.gauss(0.5, 0.17), 0.0), 1.0)
        y = 41.472 + 276.48 * min(max(rnd.gauss(0.5, 0.17), 0.0), 1.0)
        out.append('    <use xlink:href="#mdot" x="%.1f" y="%.1f" style="fill:#1f77b4;stroke:#1f77b4"/>' % (x, y))
    out.append('   </g></g>')
    for i in range(6):
        x = 57.6 + 334.8 * i / 5
        out.append('   <g id="xtick_%d"><use xlink:href="#mtick" x="%.3f" y="317.952" style="stroke:#000000;stroke-width:0.8"/></g>' % (i + 1, x))
    out.append('   <g id="patch_3"><path d="M 57.6 317.952 L 57.6 41.472" style="fill:none;stroke:#000000;stroke-width:0.8"/></g>')
    out.append('   <g id="patch_4"><path d="M 57.6 317.952 L 392.4 317.952" style="fill:none;stroke:#000000;stroke-width:0.8"/></g>')
    out.append('  </g>')
    out.append(' </g>')
    out.append('</svg>')
    return ("\n".join(out) + "\n").encode()


def soft_mask_svg():
    """Soft edges: a gradient mask, a blurred shape inside a mask, a pattern fill.
    What the draw limits of the SVG engine must keep drawing."""
    return (
        b'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 120" width="200" height="120">\n'
        b' <defs>\n'
        b'  <linearGradient id="fade" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#000000"/></linearGradient>\n'
        b'  <mask id="m1" maskUnits="userSpaceOnUse" x="0" y="0" width="200" height="120"><rect width="200" height="120" fill="url(#fade)"/></mask>\n'
        b'  <filter id="blur" x="-0.5" y="-0.5" width="2" height="2"><feGaussianBlur stdDeviation="4"/></filter>\n'
        b'  <mask id="m2" maskUnits="userSpaceOnUse" x="0" y="0" width="200" height="120"><circle cx="150" cy="60" r="34" fill="#ffffff" filter="url(#blur)"/></mask>\n'
        b'  <pattern id="dots" width="10" height="10" patternUnits="userSpaceOnUse"><circle cx="5" cy="5" r="3" fill="#22aa66"/></pattern>\n'
        b' </defs>\n'
        b' <rect width="200" height="120" fill="#ffffff"/>\n'
        b' <rect width="200" height="120" fill="url(#dots)" mask="url(#m1)"/>\n'
        b' <rect x="100" y="0" width="100" height="120" fill="#dd3333" mask="url(#m2)"/>\n'
        b'</svg>\n'
    )


def save(path, im_or_bytes, fmt=None):
    if isinstance(im_or_bytes, (bytes, bytearray)):
        with open(path, "wb") as f:
            f.write(im_or_bytes)
    else:
        im_or_bytes.save(path, fmt)


def build(out):
    os.makedirs(out, exist_ok=True)
    j = lambda n: os.path.join(out, n)
    save(j("plot.png"), plot_png(), "PNG")
    save(j("wide.png"), wide_png(), "PNG")
    save(j("tall.png"), tall_png(), "PNG")
    save(j("alpha.png"), alpha_png(), "PNG")
    save(j("gray16.png"), gray16_png(), "PNG")
    save(j("pal.png"), pal_png(), "PNG")
    save(j("photo.jpg"), photo_jpg_bytes())
    save(j("anim.gif"), gif_bytes(anim_frames(480, 320, 16, 0.0), 80, 0))
    # the first frame of anim.gif as a still picture (what text mode shows of the GIF: spec section TX2)
    Image.open(j("anim.gif")).convert("RGBA").save(j("anim_frame1.png"), "PNG")
    save(j("once.gif"), gif_bytes(anim_frames(120, 80, 4, 3.0), 50, None))
    save(j("still.webp"), webp_still_bytes())
    save(j("anim.webp"), webp_anim_bytes())
    save(j("apng.png"), apng_bytes())
    save(j("apng_hidden.png"), apng_hidden_bytes())
    save(j("bmp24.bmp"), bmp24_bytes())
    save(j("shapes.svg"), shapes_svg())
    save(j("text.svg"), text_svg())
    save(j("mpl_scatter.svg"), mpl_scatter_svg())
    save(j("soft_mask.svg"), soft_mask_svg())
    for name, w, h in REFS:
        im = Image.open(j(name))
        if getattr(im, "n_frames", 1) > 1:
            im.seek(0)
        if name.endswith(".jpg"):
            from PIL import ImageOps

            im = ImageOps.exif_transpose(im)
        im = im.convert("RGBA")
        ref = im.resize((w, h), Image.BILINEAR)
        stem = name.rsplit(".", 1)[0]
        ref.save(j("ref_%s_%dx%d.png" % (stem, w, h)), "PNG")
    for w, h in SHAPES_REFS:
        shapes_ref(w, h).save(j("ref_shapes_draw_%dx%d.png" % (w, h)), "PNG")


def check():
    """Rebuild into a scratch folder and compare with the committed files."""
    with tempfile.TemporaryDirectory() as tmp:
        build(tmp)
        bad = []
        for n in sorted(os.listdir(tmp)):
            a = open(os.path.join(tmp, n), "rb").read()
            p = os.path.join(DEFAULT_OUT, n)
            if not os.path.exists(p) or open(p, "rb").read() != a:
                bad.append(n)
        extra = sorted(set(os.listdir(DEFAULT_OUT)) - set(os.listdir(tmp)) - {"demo.gif"})
        if bad or extra:
            print("differs:", bad, "extra:", extra)
            return 1
        print("fixtures are up to date")
        return 0


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=DEFAULT_OUT)
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    if a.check:
        sys.exit(check())
    build(a.out)
    print("wrote", len(os.listdir(a.out)), "files to", a.out)
