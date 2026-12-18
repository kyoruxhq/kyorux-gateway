"""Kyorux API Gateway logo set (v2: head redrawn from the reference isotype).

Usage: make brand  (requires fonttools; Google Chrome to export PNG)
"""
import math
import os
import random

from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.ttLib import TTFont

from head2 import BBOX, C, MOUTH_FRONT, OUTLINE, HORNS, head2_svg, _p

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.environ.get("BRAND_OUT", os.path.join(HERE, "..", "..", "docs", "brand", "svg"))
os.makedirs(OUT, exist_ok=True)

F_WORD = TTFont(os.path.join(HERE, "fonts/ArchivoBlack-Regular.ttf"))
F_SUB = TTFont(os.path.join(HERE, "fonts/FiraSans-Medium.ttf"))
F_MONO = TTFont(os.path.join(HERE, "fonts/JetBrainsMono-ExtraBold.ttf"))

INK_LIGHT = "#0b4a50"
INK_DARK = "#ffffff"
ACCENT = "#e8792f"
BREATH = ["#efa23a", "#ea8432", "#e2603c", "#d6404a"]
BG_DARK = "#141c26"

HTTP_CODES = [
    "200", "201", "202", "204", "206", "301", "302", "304", "307", "308",
    "400", "401", "403", "404", "405", "408", "409", "410", "413", "415",
    "418", "422", "429", "500", "501", "502", "503", "504",
]


def text_path(font, text, size, x, y, tracking=0.0):
    gs, cmap = font.getGlyphSet(), font.getBestCmap()
    scale = size / font["head"].unitsPerEm
    pen = SVGPathPen(gs)
    cx = x
    for ch in text:
        g = cmap[ord(ch)]
        gs[g].draw(TransformPen(pen, (scale, 0, 0, -scale, cx, y)))
        cx += gs[g].width * scale + tracking * size
    return pen.getCommands(), cx - x - (tracking * size if text else 0)


def head(x, y, width, mono=None):
    """Places the head with its bounding box (BBOX) starting at (x, y) with that width.
    Returns (svg, scale, (mx, my) mouth position in canvas coordinates)."""
    bx0, by0, bx1, _ = BBOX
    s = width / (bx1 - bx0)
    tx, ty = x - bx0 * s, y - by0 * s
    g = f'<g transform="translate({tx:.2f},{ty:.2f}) scale({s:.4f})">{head2_svg(mono)}</g>'
    return g, s, (tx + MOUTH_FRONT[0] * s, ty + MOUTH_FRONT[1] * s)


def breath(ox, oy, length, rise, spread, n, seed, min_size, max_size, mono=None, curve=True):
    """Stream of real HTTP status codes. curve=True: rises in an arc (main logo)."""
    rnd = random.Random(seed)
    boxes, out = [], []
    tries = 0
    while len(out) < n and tries < 60000:
        tries += 1
        t = rnd.random() ** 0.8
        x = ox + t * length
        cy = oy - (rise * math.sin(t * math.pi * 0.62) if curve else rise * t)
        half = 6 + t * spread
        y = cy + rnd.uniform(-half, half)
        size = min_size + t * (max_size - min_size)
        d, w = text_path(F_MONO, rnd.choice(HTTP_CODES), size, x, y)
        b = (x - 3, y - size * 0.74 - 2, x + w + 3, y + 2)
        if any(not (b[2] < o[0] or b[0] > o[2] or b[3] < o[1] or b[1] > o[3]) for o in boxes):
            continue
        boxes.append(b)
        col = mono or BREATH[min(3, int(t * 4))]
        out.append(f'<path d="{d}" fill="{col}"/>')
    return "".join(out)


def svg(w, h, body, bg=None):
    rect = f'<rect width="{w}" height="{h}" fill="{bg}"/>' if bg else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
            f'role="img" aria-label="Kyorux API Gateway"><title>Kyorux API Gateway</title>{rect}{body}</svg>\n')


def write(name, content):
    with open(os.path.join(OUT, name), "w") as f:
        f.write(content)


# ---------------------------------------------------------------- piezas
def principal(theme="light", mono=None):
    """Main logo layout: head, arched breath and the name on one line."""
    ink = mono or (INK_LIGHT if theme == "light" else INK_DARK)
    acc = mono or ACCENT
    h, _, (mx, my) = head(40, 60, 440, mono)
    br = breath(mx + 6, my + 10, 800, 90, 72, n=160, seed=21, min_size=14, max_size=30, mono=mono)
    d1, w1 = text_path(F_WORD, "KYORUX", 112, 478, 452)
    d2, w2 = text_path(F_SUB, "API Gateway", 106, 478 + w1 + 32, 452)
    words = f'<path d="{d1}" fill="{ink}"/><path d="{d2}" fill="{acc}"/>'
    w = int(max(478 + w1 + 32 + w2, mx + 6 + 800 + 60) + 40)
    return svg(w, 500, h + br + words)


def horizontal(theme="light", mono=None):
    """Horizontal layout: head + name on two lines, no breath."""
    ink = mono or (INK_LIGHT if theme == "light" else INK_DARK)
    acc = mono or ACCENT
    h, _, _ = head(30, 30, 380, mono)
    d1, w1 = text_path(F_WORD, "KYORUX", 170, 450, 210)
    sub = "API GATEWAY"
    _, w0 = text_path(F_WORD, sub, 80, 0, 0)
    tr = (w1 - w0) / (len(sub) - 1) / 80
    d2, _ = text_path(F_WORD, sub, 80, 452, 318, tracking=tr)
    return svg(int(450 + w1 + 40), 380, h + f'<path d="{d1}" fill="{ink}"/><path d="{d2}" fill="{acc}"/>')


def isotype(mono=None):
    h, _, (mx, my) = head(40, 40, 500, mono)
    br = breath(mx + 8, my, 720, 40, 120, n=80, seed=5, min_size=13, max_size=36, mono=mono, curve=False)
    return svg(1340, 520, h + br)


def symbol(mono=None):
    h, _, _ = head(28, 40, 456, mono)
    return svg(512, 512, h)


def favicon():
    h, _, _ = head(14, 66, 486)
    return svg(512, 512, '<defs><clipPath id="r"><rect width="512" height="512" rx="104"/></clipPath></defs>'
               f'<g clip-path="url(#r)"><rect width="512" height="512" fill="{BG_DARK}"/>{h}</g>')


def favicon_small():
    """Flat silhouette for 16-48 px."""
    bx0, by0, bx1, _ = BBOX
    s = 496 / (bx1 - bx0)
    tx, ty = 8 - bx0 * s, 62 - by0 * s
    horns = ""
    body = (f'<g transform="translate({tx:.2f},{ty:.2f}) scale({s:.4f})">{horns}'
            f'<polygon points="{_p(OUTLINE)}" fill="{C["l2"]}"/>'
            '<polygon points="730,175 820,180 776,232" fill="#141c26"/></g>')
    return svg(512, 512, '<defs><clipPath id="r"><rect width="512" height="512" rx="104"/></clipPath></defs>'
               f'<g clip-path="url(#r)"><rect width="512" height="512" fill="{BG_DARK}"/>{body}</g>')


PIECES = {
    "kyorux-logo-light.svg": principal("light"),
    "kyorux-logo-dark.svg": principal("dark"),
    "kyorux-horizontal-light.svg": horizontal("light"),
    "kyorux-horizontal-dark.svg": horizontal("dark"),
    "kyorux-isotype.svg": isotype(),
    "kyorux-symbol.svg": symbol(),
    "kyorux-logo-mono.svg": principal(mono="#000000"),
    "kyorux-symbol-mono.svg": symbol(mono="#000000"),
    "kyorux-favicon.svg": favicon(),
    "kyorux-favicon-16-32.svg": favicon_small(),
}

if __name__ == "__main__":
    for name, content in PIECES.items():
        write(name, content)
    print("\n".join(PIECES))
