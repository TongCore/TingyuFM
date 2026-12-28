#!/usr/bin/env python3
"""Generate the Tingyu FM app icon (pure stdlib, no PIL needed).

Design: a simple red music icon in the style the user picked -- a
full-bleed coral-to-deep-red gradient square with one big soft
white-pink eighth note whose flag opens into a leaf, with a fine
leaf vein. Drawn from scratch here; minimal, readable at small size.

Writes every size referenced by AppIcon.appiconset/Contents.json.
Run automatically from scripts/build-ipa.sh; can also be run by hand:
    python3 scripts/generate-icon.py
"""
import math
import os
import struct
import zlib

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
ICON_DIR = os.path.join(ROOT, "TingyuFM", "Assets.xcassets", "AppIcon.appiconset")

SIZES = {
    "icon-40.png": 40,
    "icon-58.png": 58,
    "icon-60.png": 60,
    "icon-80.png": 80,
    "icon-87.png": 87,
    "icon-120.png": 120,
    "icon-180.png": 180,
    "icon-1024.png": 1024,
}


def clamp(v, lo=0.0, hi=1.0):
    return lo if v < lo else hi if v > hi else v


def smoothstep(edge0, edge1, x):
    t = clamp((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def mix(a, b, t):
    return (a[0] + (b[0] - a[0]) * t,
            a[1] + (b[1] - a[1]) * t,
            a[2] + (b[2] - a[2]) * t)


def over(base, color, alpha):
    return mix(base, color, clamp(alpha))


# palette (0..1 rgb)
RED_LIGHT = (1.00, 0.38, 0.34)    # coral glow, top-left
RED_MID = (0.96, 0.10, 0.20)      # main red
RED_DEEP = (0.82, 0.00, 0.16)     # deep red, bottom-right
NOTE_TOP = (1.00, 0.99, 0.98)     # near white at the leaf tip
NOTE_BOT = (1.00, 0.82, 0.86)     # pale pink at the note head
VEIN = (0.98, 0.62, 0.68)         # soft pink leaf vein
SHADOW = (0.62, 0.00, 0.10)       # note drop shadow on the red

# note geometry, coordinates -1..1, y down
HEAD_C = (-0.20, 0.46)
HEAD_R = (0.305, 0.262)
HEAD_ROT = -0.30                  # radians, head tilts up to the right
STEM_A = (0.025, 0.46)            # stem bottom (inside the head)
STEM_B = (0.025, -0.38)           # stem top (inside the leaf)
STEM_R = 0.068
LEAF_BASE = (-0.05, -0.26)        # leaf grows out of the stem top
LEAF_TIP = (0.74, -0.66)
LEAF_W = 0.315                    # max half width of the leaf


def seg_dist(px, py, ax, ay, bx, by):
    vx, vy = bx - ax, by - ay
    t = clamp(((px - ax) * vx + (py - ay) * vy) / (vx * vx + vy * vy))
    return math.hypot(px - (ax + vx * t), py - (ay + vy * t))


def leaf_frame(x, y):
    """Return (t along leaf 0..1, signed perp distance from centreline)."""
    ax, ay = LEAF_BASE
    vx, vy = LEAF_TIP[0] - ax, LEAF_TIP[1] - ay
    length = math.hypot(vx, vy)
    ux, uy = vx / length, vy / length
    dx, dy = x - ax, y - ay
    u = dx * ux + dy * uy
    v = -dx * uy + dy * ux
    t = u / length
    # centreline bows slightly upward (negative v side is up-left)
    vc = -0.055 * math.sin(math.pi * clamp(t))
    return t, v - vc, length


def leaf_half_width(t):
    # pointed at both ends, fullest a little past the middle
    return LEAF_W * (math.sin(math.pi * clamp(t) ** 0.82) ** 0.85)


def note_sdf(x, y):
    """Signed distance to the whole note (head + stem + leaf)."""
    # head: rotated ellipse
    dx, dy = x - HEAD_C[0], y - HEAD_C[1]
    c, s = math.cos(HEAD_ROT), math.sin(HEAD_ROT)
    ex = (dx * c - dy * s) / HEAD_R[0]
    ey = (dx * s + dy * c) / HEAD_R[1]
    d_head = (math.hypot(ex, ey) - 1.0) * HEAD_R[1]

    # stem: straight bar, both ends buried in head / leaf
    bx = abs(x - STEM_A[0]) - STEM_R
    by = abs(y - (STEM_A[1] + STEM_B[1]) / 2.0) - abs(STEM_A[1] - STEM_B[1]) / 2.0
    d_stem = math.hypot(max(bx, 0.0), max(by, 0.0)) + min(max(bx, by), 0.0)

    # leaf flag
    t, v, length = leaf_frame(x, y)
    d_leaf = abs(v) - leaf_half_width(t)
    if t < 0.0:
        d_leaf = max(d_leaf, -t * length)
    elif t > 1.0:
        d_leaf = max(d_leaf, (t - 1.0) * length)

    return min(d_head, d_stem, d_leaf)


def vein_dist(x, y):
    """Distance to the leaf centre vein, a gentle curve base -> tip."""
    pts = []
    for i in range(9):
        t = 0.06 + 0.88 * i / 8.0
        ax, ay = LEAF_BASE
        vx, vy = LEAF_TIP[0] - ax, LEAF_TIP[1] - ay
        length = math.hypot(vx, vy)
        ux, uy = vx / length, vy / length
        vc = -0.055 * math.sin(math.pi * t)
        pts.append((ax + vx * t - uy * vc, ay + vy * t + ux * vc))
    return min(seg_dist(x, y, pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1])
               for i in range(len(pts) - 1))


def render(size=1024):
    """Render the master icon as rows of RGB bytes. Full bleed, no alpha."""
    aa = 2.4 / size
    rows = []
    for py in range(size):
        y = (py + 0.5) / size * 2.0 - 1.0
        row = bytearray(size * 3)
        for px in range(size):
            x = (px + 0.5) / size * 2.0 - 1.0

            # red gradient: coral glow top-left into deep red bottom-right
            t = clamp(0.52 + 0.34 * y + 0.22 * x)
            col = mix(RED_LIGHT, RED_MID, smoothstep(0.0, 0.55, t))
            col = mix(col, RED_DEEP, smoothstep(0.55, 1.0, t))
            glow = math.exp(-((x + 0.85) ** 2 + (y + 0.9) ** 2) * 1.15)
            col = over(col, (1.0, 0.55, 0.46), glow * 0.35)

            # soft shadow under the note, offset down-right
            d_shadow = note_sdf(x - 0.022, y - 0.038)
            col = over(col, SHADOW,
                       0.34 * (1.0 - smoothstep(-0.012, 0.075, d_shadow)))

            # the note itself, white at the leaf fading to pale pink
            d = note_sdf(x, y)
            note_col = mix(NOTE_TOP, NOTE_BOT, clamp(0.5 + 0.52 * y - 0.10 * x))
            # gentle sheen across the leaf
            t_leaf, v_leaf, _ = leaf_frame(x, y)
            if 0.0 < t_leaf < 1.0:
                sheen = math.exp(-((v_leaf + 0.10) ** 2) * 26.0) * 0.10
                note_col = over(note_col, (1.0, 1.0, 1.0), sheen)
            col = over(col, note_col, 1.0 - smoothstep(-aa, aa, d))

            # leaf vein, only inside the leaf
            if d < 0.0 and 0.0 < t_leaf < 1.0:
                vd = vein_dist(x, y)
                col = over(col, VEIN,
                           0.42 * (1.0 - smoothstep(0.005, 0.006 + aa * 1.5, vd)))

            i = px * 3
            row[i] = int(clamp(col[0]) * 255 + 0.5)
            row[i + 1] = int(clamp(col[1]) * 255 + 0.5)
            row[i + 2] = int(clamp(col[2]) * 255 + 0.5)
        rows.append(bytes(row))
    return rows


def resize(rows, src, dst):
    """Bilinear downscale of RGB rows."""
    if dst == src:
        return rows
    out = []
    scale = src / dst
    for py in range(dst):
        sy = (py + 0.5) * scale - 0.5
        y0 = max(0, min(src - 1, int(math.floor(sy))))
        y1 = min(src - 1, y0 + 1)
        fy = clamp(sy - y0)
        row = bytearray(dst * 3)
        r0, r1 = rows[y0], rows[y1]
        for px in range(dst):
            sx = (px + 0.5) * scale - 0.5
            x0 = max(0, min(src - 1, int(math.floor(sx))))
            x1 = min(src - 1, x0 + 1)
            fx = clamp(sx - x0)
            i, a, b = px * 3, x0 * 3, x1 * 3
            for c in range(3):
                top = r0[a + c] * (1 - fx) + r0[b + c] * fx
                bot = r1[a + c] * (1 - fx) + r1[b + c] * fx
                row[i + c] = int(top * (1 - fy) + bot * fy + 0.5)
        out.append(bytes(row))
    return out


def write_png(path, rows, size):
    raw = b"".join(b"\x00" + r for r in rows)

    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 9))
           + chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(png)


def main():
    os.makedirs(ICON_DIR, exist_ok=True)
    master = render(1024)
    for name, size in sorted(SIZES.items()):
        write_png(os.path.join(ICON_DIR, name), resize(master, 1024, size), size)
        print("wrote", name, size)


if __name__ == "__main__":
    main()
