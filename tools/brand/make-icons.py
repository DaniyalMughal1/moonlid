#!/usr/bin/env python3
"""Draw every Moonlid icon and brand image from code, so they can be redrawn.

    ~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/python/bin/python3 -I \
        tools/brand/make-icons.py [--preview DIR]

Needs Pillow and NumPy. Run from anywhere; paths are relative to the repo.

The art (from the Moonlid brand kit): a lit moon disc with a dark lid closed
over most of it, leaving a cream lower crescent, with a soft 8x8 Bayer-dithered
glow on an ink background, and one small ember dot at upper right. Large sizes
keep the dithered pixel look (a low-res grid, scaled up by whole cells); below
about 160 px a dither turns to mush, so small sizes draw a solid crescent, a
faint smooth glow and a slightly bigger dot instead.

Writes:
  Mac/Assets.xcassets/AppIcon.appiconset/*.png          (ember dot)
  Mac/Assets.xcassets/AppIcon-Dev.appiconset/*.png      (Signal-blue dot)
  MacReceiver/Assets.xcassets/AppIcon(.|-Dev).appiconset (same art)
  iOS/Assets.xcassets/AppIcon.appiconset/*.png
  iOS/Assets.xcassets/MeowLogo.imageset/meowlogo.png    (Home header art)
  docs/assets/icon.png (512) and docs/assets/social-preview.png (1280x640)
"""
import argparse
import json
import math
import os
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

NIGHT = (0x0B, 0x0C, 0x10)
INK_TOP = (0x17, 0x19, 0x20)
SURFACE = (0x14, 0x16, 0x1C)
MOON = (0xE9, 0xE2, 0xCC)
EMBER = (0xFF, 0x5B, 0x37)
SIGNAL = (0x7C, 0xC7, 0xFF)
TEXT = (0xEC, 0xE8, 0xDE)
MUTED = (0x9A, 0xA0, 0xAB)

BAYER = np.array([0, 32, 8, 40, 2, 34, 10, 42, 48, 16, 56, 24, 50, 18, 58, 26, 12, 44, 4, 36, 14, 46, 6, 38,
                  60, 28, 52, 20, 62, 30, 54, 22, 3, 35, 11, 43, 1, 33, 9, 41, 51, 19, 59, 27, 49, 17, 57, 25,
                  15, 47, 7, 39, 13, 45, 5, 37, 63, 31, 55, 23, 61, 29, 53, 21], dtype=float).reshape(8, 8)
BAYER = (BAYER + 0.5) / 64.0

R = 0.34      # moon radius in moon space
LID = 0.17    # how far the lid circle sits above the moon
ZOOM = 1.25   # the icon samples moon space at 1.25x, so the moon fills ~54% of the width
DOT = (0.75, 0.25)
DOT_R2 = 0.004  # dot radius ~0.063 of the canvas


def moon_value(u, v, t=1.0, lid=LID):
    """The kit's moon(): brightness 0..1 at moon-space (u, v); arrays welcome."""
    dx, dy = u - 0.5, v - 0.5
    d = np.hypot(dx, dy)
    ly = 0.5 - lid
    ld = np.hypot(dx, v - ly) - R * 1.02
    inside = d < R
    lid_v = 0.05 + 0.03 * np.sin(t * 1.3 + u * 9)
    crescent = np.clip(0.25 + ld / 0.11, 0, 1) * 0.95 + 0.05
    glow = 0.32 * np.exp(-(d - R) * 13) * (0.55 + 0.45 * np.clip((v - 0.35) * 2.2, 0, 1)) \
        * (1 + 0.08 * np.sin(t + d * 30))
    return np.where(inside, np.where(ld < 0, lid_v, crescent), glow)


def to_moon_space(u, v):
    return 0.5 + (u - 0.5) * ZOOM, 0.52 + (v - 0.5) * ZOOM


def background(size):
    """The ink gradient, top #171920 to bottom #0B0C10."""
    t = np.linspace(0, 1, size).reshape(size, 1, 1)
    top, bottom = np.array(INK_TOP, float), np.array(NIGHT, float)
    col = top * (1 - t) + bottom * t
    return np.broadcast_to(col, (size, size, 3)).copy()


def dithered(size, dot_color, cells):
    """The pixel-dithered icon: a cells x cells grid, scaled up by whole cells, then to size."""
    k = max(1, math.ceil(size / cells))
    n = cells
    y, x = np.mgrid[0:n, 0:n]
    u, v = x / n, y / n
    mu, mv = to_moon_space(u, v)
    lit = moon_value(mu, mv) > BAYER[y & 7, x & 7]
    dot = (u - DOT[0]) ** 2 + (v - DOT[1]) ** 2 < DOT_R2
    big = n * k
    img = background(big)
    lit_big = np.kron(lit, np.ones((k, k), bool))
    if cells >= 90:
        dot_big = np.kron(dot, np.ones((k, k), bool))
    else:
        # On a coarser grid a pixel circle turns into a plus sign: draw the dot smooth.
        yy, xx = np.mgrid[0:big, 0:big]
        dot_big = ((xx + 0.5) / big - DOT[0]) ** 2 + ((yy + 0.5) / big - DOT[1]) ** 2 < DOT_R2
    img[lit_big] = MOON
    img[dot_big] = dot_color
    im = Image.fromarray(img.astype(np.uint8), "RGB")
    return im if big == size else im.resize((size, size), Image.LANCZOS)


def solid(size, dot_color):
    """Small sizes: a solid crescent, a smooth faint glow and a slightly bigger dot."""
    ss = 8
    n = size * ss
    y, x = np.mgrid[0:n, 0:n]
    u, v = (x + 0.5) / n, (y + 0.5) / n
    mu, mv = to_moon_space(u, v)
    dx, dy = mu - 0.5, mv - 0.5
    d = np.hypot(dx, dy)
    # At 16-32 px a thinner lid keeps the crescent at least two pixels deep, and a dimmer
    # glow keeps it from reading as a ring.
    lid, glow_peak = (0.14, 0.20) if size <= 32 else (LID, 0.30)
    ld = np.hypot(dx, mv - (0.5 - lid)) - R * 1.02
    crescent = (d < R) & (ld >= 0)
    glow = np.where(d >= R, glow_peak * np.exp(-(d - R) * 13) * (0.55 + 0.45 * np.clip((mv - 0.35) * 2.2, 0, 1)), 0)
    img = background(n)
    moon = np.array(MOON, float)
    img = img * (1 - glow[..., None]) + moon * glow[..., None]
    img[crescent] = MOON
    dot_r = 0.085 if size <= 32 else 0.07
    dot = (u - DOT[0]) ** 2 + (v - DOT[1]) ** 2 < dot_r ** 2
    img[dot] = dot_color
    return Image.fromarray(img.astype(np.uint8), "RGB").resize((size, size), Image.LANCZOS)


def icon(size, dot_color=EMBER):
    if size < 160:
        return solid(size, dot_color)
    return dithered(size, dot_color, cells=min(96, size // 3))


def write_appiconset(folder, dot_color):
    with open(os.path.join(folder, "Contents.json")) as f:
        contents = json.load(f)
    done = {}
    for entry in contents["images"]:
        name = entry.get("filename")
        if not name:
            continue
        pts = float(entry["size"].split("x")[0])
        px = int(round(pts * int(entry["scale"].rstrip("x"))))
        if name in done:
            assert done[name] == px, (folder, name)
            continue
        icon(px, dot_color).save(os.path.join(folder, name), optimize=True)
        done[name] = px
    return done


def rounded(im, radius_frac=0.2237):
    """A transparent-cornered copy (for README and the in-app header, not app icons)."""
    size = im.size[0]
    ss = 4
    mask = Image.new("L", (size * ss, size * ss), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size * ss - 1, size * ss - 1],
                                           radius=int(size * ss * radius_frac), fill=255)
    out = im.convert("RGBA")
    out.putalpha(mask.resize((size, size), Image.LANCZOS))
    return out


# A 5x7 dot-matrix face for the wordmark (Doto isn't available offline).
GLYPHS = {
    "M": ["10001", "11011", "10101", "10101", "10001", "10001", "10001"],
    "o": ["00000", "00000", "01110", "10001", "10001", "10001", "01110"],
    "n": ["00000", "00000", "10110", "11001", "10001", "10001", "10001"],
    "l": ["01100", "00100", "00100", "00100", "00100", "00100", "01110"],
    "i": ["00100", "00000", "01100", "00100", "00100", "00100", "01110"],
    "d": ["00001", "00001", "01101", "10011", "10001", "10011", "01101"],
}


def draw_wordmark(draw, text, x, y, pitch, color, dim=None):
    dot = pitch * 0.78
    for ch in text:
        rows = GLYPHS[ch]
        for r, row in enumerate(rows):
            for c, bit in enumerate(row):
                cx, cy = x + c * pitch + pitch / 2, y + r * pitch + pitch / 2
                if bit == "1":
                    draw.ellipse([cx - dot / 2, cy - dot / 2, cx + dot / 2, cy + dot / 2], fill=color)
                elif dim:
                    d2 = dot * 0.28
                    draw.ellipse([cx - d2 / 2, cy - d2 / 2, cx + d2 / 2, cy + d2 / 2], fill=dim)
        x += (len(rows[0]) + 1) * pitch
    return x


def wordmark_width(text, pitch):
    return sum((len(GLYPHS[ch][0]) + 1) * pitch for ch in text) - pitch


def system_font(size):
    for path in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"):
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    return ImageFont.load_default()


def social_preview(path):
    w, h = 1280, 640
    ss = 2
    im = Image.new("RGB", (w * ss, h * ss), NIGHT)
    art = rounded(dithered(360 * ss, EMBER, cells=96))
    im.paste(art, (110 * ss, (h - 360) // 2 * ss), art)
    draw = ImageDraw.Draw(im)
    pitch = 16 * ss
    x0, y0 = 540 * ss, 214 * ss
    draw_wordmark(draw, "Moonlid", x0, y0, pitch, MOON, dim=(0x2A, 0x2E, 0x38))
    font = system_font(38 * ss)
    draw.text((x0, y0 + 7 * pitch + 44 * ss), "A remote for the agent on your Mac.", font=font, fill=TEXT)
    im.resize((w, h), Image.LANCZOS).save(path, optimize=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--preview", help="also write 16/32/64 px previews (and 8x enlargements) here")
    args = ap.parse_args()

    for app in ("Mac", "MacReceiver"):
        write_appiconset(os.path.join(ROOT, app, "Assets.xcassets", "AppIcon.appiconset"), EMBER)
        write_appiconset(os.path.join(ROOT, app, "Assets.xcassets", "AppIcon-Dev.appiconset"), SIGNAL)
    write_appiconset(os.path.join(ROOT, "iOS", "Assets.xcassets", "AppIcon.appiconset"), EMBER)

    # The iPhone Home header lays the image out by a squircle spanning 1118 of 1254 px.
    header = Image.new("RGBA", (1254, 1254), (0, 0, 0, 0))
    art = rounded(icon(1118))
    header.paste(art, (68, 68), art)
    header.save(os.path.join(ROOT, "iOS", "Assets.xcassets", "MeowLogo.imageset", "meowlogo.png"), optimize=True)

    docs = os.path.join(ROOT, "docs", "assets")
    os.makedirs(docs, exist_ok=True)
    rounded(icon(512)).save(os.path.join(docs, "icon.png"), optimize=True)
    social_preview(os.path.join(docs, "social-preview.png"))

    if args.preview:
        os.makedirs(args.preview, exist_ok=True)
        for name, color in (("release", EMBER), ("dev", SIGNAL)):
            for px in (16, 32, 64, 128):
                im = icon(px, color)
                im.save(os.path.join(args.preview, f"{name}-{px}.png"))
                im.resize((px * 8, px * 8), Image.NEAREST).save(os.path.join(args.preview, f"{name}-{px}-x8.png"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
