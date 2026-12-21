"""Generate KOSyncBLEProxy logo variants as SVG.

Usage: python3 tools/logo/logo.py OUT_DIR. The chosen logo is bg-teal.svg (copied to docs/logo.svg).
"""
import math, sys, os

OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)

def pt(cx, cy, r, deg):
    a = math.radians(deg)
    return cx + r * math.cos(a), cy - r * math.sin(a)

def f(x):
    return f"{x:.1f}"

def sync(cx, cy, R, sw, color, gap=26, head=2.5):
    """Two arcs with arrowheads, 180-degree rotational symmetry (counter-clockwise flow)."""
    out = []
    head_ang = math.degrees(sw * 1.25 / R)  # angular length of arrowhead
    for start in (0, 180):
        a0 = start + gap / 2
        a1 = start + 180 - gap / 2 - head_ang  # arrow base
        x0, y0 = pt(cx, cy, R, a0)
        x1, y1 = pt(cx, cy, R, a1 + 1)
        out.append(f'<path d="M{f(x0)} {f(y0)} A{R} {R} 0 0 0 {f(x1)} {f(y1)}" '
                   f'fill="none" stroke="{color}" stroke-width="{sw}" stroke-linecap="round"/>')
        # arrowhead: base straddles circle at a1, tip on circle at a1 + head_ang
        bi = pt(cx, cy, R - sw * head / 2, a1)
        bo = pt(cx, cy, R + sw * head / 2, a1)
        tip = pt(cx, cy, R, a1 + head_ang)
        out.append(f'<path d="M{f(bi[0])} {f(bi[1])} L{f(bo[0])} {f(bo[1])} L{f(tip[0])} {f(tip[1])} Z" '
                   f'fill="{color}" stroke="{color}" stroke-width="{sw*0.3:.1f}" stroke-linejoin="round"/>')
    return "\n".join(out)

def bt(cx, cy, h, w, sw, color):
    p = [(-w, -h / 2), (w, h / 2), (0, h), (0, -h), (w, -h / 2), (-w, h / 2)]
    d = "M" + " L".join(f"{f(cx+x)} {f(cy+y)}" for x, y in p)
    return (f'<path d="{d}" fill="none" stroke="{color}" stroke-width="{sw}" '
            f'stroke-linecap="round" stroke-linejoin="round"/>')

def book(color, spine_gap=7, top=96, bottom=404, left=72, right=440, cy=256, sag=28, cover=True):
    """Open book seen from the front; pages bow up and dip toward the spine, thin cover beneath."""
    paths = []
    for side in (-1, 1):
        sx = cy + side * spine_gap
        ox = cy + side * (cy - left)
        d = (f"M{f(sx)} {top+sag} "
             f"C{f(sx + side*40)} {top+sag-34} {f(ox - side*100)} {top-14} {f(ox)} {top} "
             f"L{f(ox)} {bottom-sag} "
             f"C{f(ox - side*100)} {bottom-sag-14} {f(sx + side*40)} {bottom-34} {f(sx)} {bottom} Z")
        paths.append(f'<path d="{d}" fill="{color}"/>')
        if cover:
            g = 16  # gap between pages and cover
            cx0 = ox + side * 18
            d2 = (f"M{f(cx0)} {top+30} L{f(cx0)} {bottom-sag+g} "
                  f"C{f(ox - side*100)} {bottom-sag+g-14} {f(sx + side*40)} {bottom+g-34} {f(cy)} {bottom+g+4}")
            paths.append(f'<path d="{d2}" fill="none" stroke="{color}" stroke-width="10" '
                         f'stroke-linecap="round" stroke-linejoin="round"/>')
    return "\n".join(paths)

def svg(body, bg=None, rx=112):
    bgr = f'<rect width="512" height="512" rx="{rx}" fill="{bg}"/>' if bg else ""
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">\n{bgr}\n{body}\n</svg>\n'

NAVY, CREAM, BLUE, INK = "#1D3557", "#F6F1E7", "#2F7BF5", "#16263D"
CX, CY, R = 256, 252, 92

def badge(bg, page, disc, glyph):
    """Filled disc over the book, knocked out with a ring of background colour."""
    return svg("\n".join([
        book(page),
        f'<circle cx="{CX}" cy="{CY}" r="{R+46}" fill="{bg}"/>',
        f'<circle cx="{CX}" cy="{CY}" r="{R+26}" fill="{disc}"/>',
        sync(CX, CY, R - 8, 15, glyph, head=3.1),
        bt(CX, CY, 46, 24, 11, glyph),
    ]), bg)

def knockout(bg, page, glyph):
    """Sync ring sits directly on the book, separated by a halo of background colour."""
    return svg("\n".join([
        book(page),
        f'<circle cx="{CX}" cy="{CY}" r="{R+34}" fill="{bg}"/>',
        sync(CX, CY, R, 17, glyph, head=3.1),
        bt(CX, CY, 52, 27, 12, glyph),
    ]), bg)

def mono(color="#FFFFFF"):
    """Single-colour, transparent background: Android notification icon / favicon."""
    return svg("\n".join([
        f'<mask id="m"><rect width="512" height="512" fill="#fff"/>'
        f'<circle cx="{CX}" cy="{CY}" r="{R+34}" fill="#000"/></mask>',
        f'<g mask="url(#m)">{book(color)}</g>',
        sync(CX, CY, R, 17, color, head=3.1),
        bt(CX, CY, 52, 27, 12, color),
    ]))

def mono_small(color="#FFFFFF"):
    """Status-bar weight: no cover line, heavier strokes, bigger glyphs."""
    return svg("\n".join([
        f'<mask id="m"><rect width="512" height="512" fill="#fff"/>'
        f'<circle cx="{CX}" cy="{CY+8}" r="{R+34}" fill="#000"/></mask>',
        f'<g mask="url(#m)">{book(color, spine_gap=12, top=84, bottom=432, left=64, cover=False)}</g>',
        sync(CX, CY+8, R+6, 38, color, gap=34, head=2.2),
        bt(CX, CY+8, 50, 28, 26, color),
    ]))

variants = {
    "a-badge-navy": badge(NAVY, CREAM, BLUE, "#FFFFFF"),
    "b-knockout-navy": knockout(NAVY, CREAM, CREAM),
    "c-knockout-light": knockout(CREAM, NAVY, BLUE),
    "d-mono": mono(),
    "e-mono-small": mono_small(),
}
for name, s in variants.items():
    with open(os.path.join(OUT, name + ".svg"), "w") as fh:
        fh.write(s)
print("\n".join(variants))

BGS = {
    "navy": ("#1D3557", CREAM),
    "ink": ("#121417", CREAM),
    "slate": ("#3B4654", CREAM),
    "teal": ("#0E4A52", CREAM),
    "forest": ("#24452F", CREAM),
    "plum": ("#3A2A55", CREAM),
    "terracotta": ("#B5523B", CREAM),
    "paper": (CREAM, NAVY),
}
for name, (bg, page) in BGS.items():
    with open(os.path.join(OUT, f"bg-{name}.svg"), "w") as fh:
        fh.write(badge(bg, page, BLUE, "#FFFFFF"))

for name, bg in {"oxblood": "#4E1518", "burgundy": "#6B1E2C", "crimson": "#8A1F24"}.items():
    with open(os.path.join(OUT, f"bg-{name}.svg"), "w") as fh:
        fh.write(badge(bg, CREAM, BLUE, "#FFFFFF"))
