#!/usr/bin/env python3
"""Generate the Tingyu FM app icon (pure stdlib, no PIL needed).

Design v2: a bright sunset-orange sky, a big cream sun disc holding
dark-teal sound bars (the song), and a deep-teal island hill with
cream wave strokes below (the island). Flat, bold, readable small.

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
SKY_TOP = (1.0, 0.76, 0.42)       # #ffc26b peach
SKY_BOT = (0.96, 0.42, 0.20)      # #f56b33 coral orange
CREAM = (1.0, 0.96, 0.88)         # #fff5e0 sun disc
TEAL = (0.03, 0.23, 0.25)         # #083b40 sound bars / island
TEAL_SOFT = (0.10, 0.42, 0.44)    # #1a6b70 wave
ORANGE = (0.96, 0.45, 0.14)       # centre bar accent

# sound bars inside the sun: (x offset, half height)
BARS = [(-0.34, 0.13), (-0.17, 0.24), (0.0, 0.33), (0.17, 0.22), (0.34, 0.12)]
BAR_R = 0.052


def seg_dist(px, py, ax, ay, bx, by):
    vx, vy = bx - ax, by - ay
    t = clamp(((px - ax) * vx + (py - ay) * vy) / (vx * vx + vy * vy))
    return math.hypot(px - (ax + vx * t), py - (ay + vy * t))


def render(size=1024):
    """Render the master icon as rows of RGB bytes. Coordinates: x,y in -1..1, y down."""
    aa = 2.2 / size
    rows = []
    sun_cx, sun_cy, sun_r = 0.0, -0.16, 0.54
    for py in range(size):
        y = (py + 0.5) / size * 2.0 - 1.0
        row = bytearray(size * 3)
        for px in range(size):
            x = (px + 0.5) / size * 2.0 - 1.0

            # sunset sky, diagonal
            t = clamp(0.5 + 0.46 * y + 0.08 * x)
            col = mix(SKY_TOP, SKY_BOT, t)

            # cream sun disc
            d_sun = math.hypot(x - sun_cx, y - sun_cy)
            col = over(col, CREAM, 1.0 - smoothstep(sun_r - aa, sun_r + aa, d_sun))

            # sound bars inside the sun
            for i, (bx, half) in enumerate(BARS):
                bd = seg_dist(x, y, bx, sun_cy - half, bx, sun_cy + half)
                bar_col = ORANGE if i == 2 else TEAL
                col = over(col, bar_col,
                           1.0 - smoothstep(BAR_R - aa, BAR_R + aa, bd))

            # island hill rising from the bottom
            ex, ey = x / 0.98, (y - 1.04) / 0.50
            d_island = (math.hypot(ex, ey) - 1.0) * 0.50
            col = over(col, TEAL, 1.0 - smoothstep(-aa, aa, d_island))

            # wave strokes on the island sea
            for base_y, amp, freq, phase, thick, wcol, alpha in (
                (0.72, 0.026, 4.4, 0.6, 0.020, CREAM, 0.95),
                (0.88, 0.030, 4.0, 2.4, 0.023, TEAL_SOFT, 0.95),
            ):
                wy = base_y + amp * math.sin(x * freq + phase)
                wd = abs(y - wy)
                end_fade = 1.0 - smoothstep(0.84, 1.0, abs(x))
                col = over(col, wcol, alpha * end_fade *
                           (1.0 - smoothstep(thick, thick + aa * 1.6, wd)))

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
