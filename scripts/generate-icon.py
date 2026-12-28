#!/usr/bin/env python3
"""Generate the Tingyu FM app icon (pure stdlib, no PIL needed).

Design: a vinyl record rising like a sun over an island sea --
dark navy/teal night, black disc with grooves, orange label with a
white play triangle, cream/teal waves below. Matches the music
site's black + orange look.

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

# filename -> pixel size (kept in sync with Contents.json)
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
NAVY = (0.035, 0.075, 0.125)      # #091320 top
TEAL_BG = (0.045, 0.20, 0.21)     # #0b3336 bottom
GLOW = (0.98, 0.48, 0.16)         # orange glow
DISC = (0.055, 0.065, 0.08)       # near-black vinyl
DISC_HI = (0.16, 0.19, 0.22)
RIM = (0.92, 0.88, 0.78)          # cream rim light
LABEL_A = (1.0, 0.58, 0.24)       # #ff943d
LABEL_B = (0.94, 0.34, 0.12)      # #f0571f
CREAM = (0.96, 0.93, 0.85)
ISLAND = (0.02, 0.11, 0.10)       # dark island silhouette
WAVE_TEAL = (0.25, 0.75, 0.72)
WAVE_CREAM = (0.93, 0.89, 0.78)
WAVE_DEEP = (0.10, 0.45, 0.48)

STARS = [(-0.72, -0.78, 0.016), (-0.45, -0.88, 0.011), (0.68, -0.82, 0.014),
         (0.84, -0.55, 0.010), (-0.86, -0.42, 0.010), (0.42, -0.90, 0.009)]


def render(size=1024):
    """Render the master icon as rows of RGB bytes. Coordinates: x,y in -1..1, y down."""
    aa = 2.2 / size  # antialiasing width in uv units
    rows = []
    disc_cx, disc_cy, disc_r = 0.0, -0.10, 0.57
    label_r = 0.235
    for py in range(size):
        y = (py + 0.5) / size * 2.0 - 1.0
        row = bytearray(size * 3)
        for px in range(size):
            x = (px + 0.5) / size * 2.0 - 1.0

            # background: navy -> teal diagonal gradient
            t = clamp(0.5 + 0.42 * y + 0.10 * x)
            col = mix(NAVY, TEAL_BG, t)

            # soft orange glow behind the disc
            dx, dy = x - disc_cx, y - disc_cy
            d_disc = math.hypot(dx, dy)
            col = over(col, GLOW, 0.34 * math.exp(-(d_disc * d_disc) / 0.55))

            # stars
            for sx, sy, sr in STARS:
                sd = math.hypot(x - sx, y - sy)
                col = over(col, CREAM, 0.75 * (1.0 - smoothstep(sr, sr + aa * 2, sd)))

            # island silhouette (wide ellipse peeking from the bottom)
            ex, ey = x / 0.82, (y - 1.08) / 0.46
            d_island = math.hypot(ex, ey) - 1.0
            col = over(col, ISLAND, 1.0 - smoothstep(-aa, aa, d_island * 0.46))

            # vinyl disc
            in_disc = 1.0 - smoothstep(disc_r - aa, disc_r + aa, d_disc)
            if in_disc > 0.0:
                # grooves: subtle concentric rings
                groove = 0.5 + 0.5 * math.sin(d_disc * 95.0)
                disc_col = mix(DISC, DISC_HI, 0.35 * groove * smoothstep(label_r, disc_r, d_disc))
                # sheen from upper-left (directional, no angular seam)
                if d_disc > 1e-6:
                    dot = clamp((-dx - dy) / (d_disc * 1.4142))
                    sheen = (dot ** 3) * 0.18
                else:
                    sheen = 0.0
                disc_col = over(disc_col, CREAM, sheen * smoothstep(label_r, disc_r, d_disc))
                col = over(col, disc_col, in_disc)

            # cream rim light around the disc
            rim = 1.0 - smoothstep(0.012, 0.012 + aa * 1.6, abs(d_disc - disc_r))
            col = over(col, RIM, 0.85 * rim)

            # orange label
            in_label = 1.0 - smoothstep(label_r - aa, label_r + aa, d_disc)
            if in_label > 0.0:
                label_col = mix(LABEL_A, LABEL_B, clamp(0.5 + 0.9 * dy))
                col = over(col, label_col, in_label)

            # white play triangle centred on the label (slightly right, optical centre)
            tx, ty = x - 0.012, y - disc_cy
            # triangle vertices: (-0.085,-0.105) (-0.085,0.105) (0.115,0)
            # inside test via barycentric signs
            def sign(ax, ay, bx, by, cx, cy):
                return (ax - cx) * (by - cy) - (bx - cx) * (ay - cy)
            d1 = sign(tx, ty, -0.085, -0.105, -0.085, 0.105)
            d2 = sign(tx, ty, -0.085, 0.105, 0.115, 0.0)
            d3 = sign(tx, ty, 0.115, 0.0, -0.085, -0.105)
            inside = (d1 >= 0 and d2 >= 0 and d3 >= 0) or (d1 <= 0 and d2 <= 0 and d3 <= 0)

            def seg_dist(px_, py_, ax, ay, bx, by):
                vx, vy = bx - ax, by - ay
                t_ = clamp(((px_ - ax) * vx + (py_ - ay) * vy) / (vx * vx + vy * vy))
                return math.hypot(px_ - (ax + vx * t_), py_ - (ay + vy * t_))

            tri_d = 1.0
            if abs(tx) < 0.22 and abs(ty) < 0.22:
                tri_d = min(seg_dist(tx, ty, -0.085, -0.105, -0.085, 0.105),
                            seg_dist(tx, ty, -0.085, 0.105, 0.115, 0.0),
                            seg_dist(tx, ty, 0.115, 0.0, -0.085, -0.105))
            signed = tri_d if inside else -tri_d
            col = over(col, CREAM, clamp(signed / (aa * 2.0) + 0.5))

            # sea waves: three sine strokes across the bottom
            for base_y, amp, freq, phase, thick, wcol, alpha in (
                (0.60, 0.028, 4.6, 0.4, 0.020, WAVE_TEAL, 0.95),
                (0.74, 0.032, 4.1, 2.2, 0.024, WAVE_CREAM, 0.95),
                (0.89, 0.030, 4.9, 4.0, 0.022, WAVE_DEEP, 0.90),
            ):
                wy = base_y + amp * math.sin(x * freq + phase)
                wd = abs(y - wy)
                # fade wave ends so they don't slam into the icon edge
                end_fade = 1.0 - smoothstep(0.86, 1.0, abs(x))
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
