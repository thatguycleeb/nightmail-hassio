#!/usr/bin/env python3
"""Draws nightmail/icon.png (128x128) and nightmail/logo.png (250x100): original artwork, an envelope and a crescent.

Needs Pillow and the Noto Sans Bold font (NOTO below). Deterministic for a given Pillow and font version.
Run from the repository root: python3 -I tools/make-icons.py
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

NOTO = "/usr/share/fonts/noto/NotoSans-Bold.ttf"
NAVY, PAPER, FLAP, MOON, INK = (22, 36, 71), (245, 247, 252), (201, 211, 232), (255, 204, 77), (88, 104, 142)
S = 8  # supersampling factor for smooth edges


def glyph(size):
    """The icon at size x size px: navy rounded square, envelope with flap, crescent moon top right."""
    n = size * S
    im = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    u = n / 128
    d.rounded_rectangle([0, 0, n - 1, n - 1], radius=24 * u, fill=NAVY)
    box = [20 * u, 44 * u, 108 * u, 100 * u]  # envelope body
    d.rounded_rectangle(box, radius=6 * u, fill=PAPER)
    d.polygon([(box[0], box[1] + 3 * u), (64 * u, 78 * u), (box[2], box[1] + 3 * u), (box[2], box[1] + 14 * u),
               (64 * u, 90 * u), (box[0], box[1] + 14 * u)], fill=FLAP)
    d.line([(box[0] + 3 * u, box[1] + 4 * u), (64 * u, 80 * u), (box[2] - 3 * u, box[1] + 4 * u)], fill=NAVY, width=int(3 * u))
    # crescent: a yellow disc with a navy disc cut out of it
    cx, cy, r = 92 * u, 28 * u, 14 * u
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=MOON)
    d.ellipse([cx - r + 8 * u, cy - r - 4 * u, cx + r + 8 * u, cy + r - 4 * u], fill=NAVY)
    return im.resize((size, size), Image.LANCZOS)


def main():
    out = Path("nightmail")
    glyph(128).save(out / "icon.png", optimize=True)
    logo = Image.new("RGBA", (250, 100), (0, 0, 0, 0))
    logo.paste(glyph(76), (6, 12))
    d = ImageDraw.Draw(logo)
    d.text((92, 50), "Nightmail", font=ImageFont.truetype(NOTO, 30), fill=INK, anchor="lm")
    logo.save(out / "logo.png", optimize=True)


main()
