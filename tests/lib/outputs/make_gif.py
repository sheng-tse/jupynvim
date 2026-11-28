#!/usr/bin/env python3
"""Makes the animated GIFs the animation tests play, with Pillow alone.

    make_gif.py OUT W H FRAMES DELAY_CS [--noise] [--loop N] [--repeat]

OUT is the file, W x H the size in pixels, FRAMES the number of frames, DELAY_CS the delay of each frame in
hundredths of a second (the unit a GIF stores: 1 is the 10 ms that browsers play as 100 ms).

  default    a vertical gradient (#1e3050 to #402060) and a circle that moves 25 pixels (at 480 pixels wide)
             to the right in every frame and changes colour: every frame differs, in any number of frames
             up to 2400 (the circle starts again every 16 frames, with another colour).
  --noise    frames of random colours, the weight of a photograph's frames: a gradient (#203040 to #506070)
             with a block of noise, half the width and half the height, that moves by 20 and 10 pixels a
             frame; a picture under 100 pixels each way is noise from edge to edge. A frame's noise is
             seeded by its number, so a file is the same on every run.
  --loop N   the animation plays N times in all (a GIF stores the repeats after the first play, which is
             what this writes: N 1 is no loop extension at all, N 2 an extension of 1, and so on).
             Without it the animation plays forever.
  --repeat   two pictures, A and B, alternate (A B A B ...): a file whose frames repeat.

Run it with a python3 that has Pillow. Prints nothing; exits 1 with a message on a bad argument.
"""
import random
import sys

from PIL import Image, ImageDraw


def usage(msg):
    sys.stderr.write("make_gif.py: %s\n" % msg)
    sys.stderr.write("usage: make_gif.py OUT W H FRAMES DELAY_CS [--noise] [--loop N] [--repeat]\n")
    sys.exit(1)


def gradient(w, h, top, bottom):
    col = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / max(h - 1, 1)
        col.putpixel((0, y), tuple(round(a + (b - a) * t) for a, b in zip(top, bottom)))
    return col.resize((w, h))


def hexc(s):
    return tuple(int(s[i:i + 2], 16) for i in (1, 3, 5))


def moving_circle(i, w, h):
    # the first 16 frames: the circle goes 25 pixels (at 480 wide) right and its colour from (0, 200, 240)
    # to (225, 200, 15); after them it comes round again with another green, so that no two frames of a
    # long animation are alike (a GIF writer merges equal neighbours, which would shorten the animation)
    im = gradient(w, h, hexc("#1e3050"), hexc("#402060"))
    step = 25 * w / 480
    r = 50 * h / 320
    cx, cy = 40 * w / 480 + (i % 16) * step, h / 2
    colour = ((i * 15) % 256, 200 - (i // 16) % 150, (240 - i * 15) % 256)
    ImageDraw.Draw(im).ellipse((cx - r, cy - r, cx + r, cy + r), fill=colour)
    return im


def noisy(i, w, h):
    rng = random.Random(i + 1)
    if w < 100 and h < 100:
        return Image.frombytes("RGB", (w, h), rng.randbytes(w * h * 3))
    im = gradient(w, h, hexc("#203040"), hexc("#506070"))
    bw, bh = max(w // 2, 1), max(h // 2, 1)
    block = Image.frombytes("RGB", (bw, bh), rng.randbytes(bw * bh * 3))
    im.paste(block, (i * 20, i * 10))
    return im


def main(argv):
    args = argv[1:]
    noise = repeat = False
    loop = None
    pos = []
    k = 0
    while k < len(args):
        a = args[k]
        if a == "--noise":
            noise = True
        elif a == "--repeat":
            repeat = True
        elif a == "--loop":
            k += 1
            if k >= len(args) or not args[k].isdigit() or int(args[k]) < 1:
                usage("--loop wants a whole number of 1 or more")
            loop = int(args[k])
        elif a.startswith("--"):
            usage("unknown option " + a)
        else:
            pos.append(a)
        k += 1
    if len(pos) != 5 or not all(p.isdigit() for p in pos[1:]):
        usage("OUT W H FRAMES DELAY_CS")
    out, (w, h, n, cs) = pos[0], (int(p) for p in pos[1:])
    if w < 1 or h < 1 or n < 1:
        usage("a size and a frame count of 1 or more")
    make = noisy if noise else moving_circle
    pictures = [make(0, w, h), make(1, w, h)] if repeat else None
    frames = []
    for i in range(n):
        im = pictures[i % 2] if pictures else make(i, w, h)
        frames.append(im.copy().quantize(256, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE))
    extra = {}
    if loop is None:
        extra["loop"] = 0
    elif loop > 1:
        extra["loop"] = loop - 1
    frames[0].save(out, save_all=True, append_images=frames[1:], duration=cs * 10, disposal=1, **extra)


if __name__ == "__main__":
    main(sys.argv)
