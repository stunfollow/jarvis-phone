#!/usr/bin/env python3
"""生成 JARVIS 图标的几套方案，供挑选。输出到 /tmp/jarvis-icons/。"""
import math
import os
from PIL import Image, ImageDraw, ImageFilter

SIZE = 2048
FINAL = 512
CX = CY = SIZE // 2

PALETTES = {
    "cyan_blue": [(0.00, (0, 229, 255)), (0.40, (10, 132, 255)), (0.75, (47, 107, 255)), (1.00, (0, 229, 255))],
    "cyan_blue_violet": [(0.00, (0, 229, 255)), (0.35, (47, 107, 255)), (0.70, (168, 85, 247)), (1.00, (0, 229, 255))],
    "pure_cyan": [(0.00, (0, 240, 255)), (0.50, (0, 180, 255)), (1.00, (0, 240, 255))],
    "violet_cyan": [(0.00, (167, 139, 250)), (0.45, (99, 102, 241)), (0.75, (0, 217, 255)), (1.00, (167, 139, 250))],
}


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))


def color_at(stops, t):
    t = t % 1.0
    for i in range(len(stops) - 1):
        t0, c0 = stops[i]
        t1, c1 = stops[i + 1]
        if t0 <= t <= t1:
            return lerp(c0, c1, (t - t0) / (t1 - t0))
    return stops[-1][1]


def arc_ring(img, stops, radius, thickness, start, sweep, alpha=255):
    d = ImageDraw.Draw(img)
    box = [CX - radius, CY - radius, CX + radius, CY + radius]
    steps = max(2, int(sweep * 2))
    for i in range(steps):
        a0 = start + i * 0.5
        c = color_at(stops, (i * 0.5) / sweep)
        d.arc(box, a0, a0 + 0.55, fill=(c[0], c[1], c[2], alpha), width=thickness)
    mid = radius - thickness / 2
    for ang, t in ((start, 0.0), (start + sweep, 1.0)):
        rad = math.radians(ang)
        px = CX + mid * math.cos(rad)
        py = CY + mid * math.sin(rad)
        c = color_at(stops, t)
        d.ellipse([px - thickness / 2, py - thickness / 2, px + thickness / 2, py + thickness / 2],
                  fill=(c[0], c[1], c[2], alpha))


def plate():
    bg = Image.new("RGBA", (SIZE, SIZE), (6, 8, 14, 255))
    d = ImageDraw.Draw(bg)
    for i in range(160):
        t = i / 159
        r = int(SIZE * 0.8 * (1 - t))
        c = (int(8 + 14 * t), int(12 + 24 * t), int(24 + 52 * t), 255)
        d.ellipse([CX - r, CY - r, CX + r, CY + r], fill=c)
    return bg


def build(stops, with_plate):
    icon = plate() if with_plate else Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))

    # 外圈三段断环
    outer = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(outer, stops, 1000, 28, -90, 90, alpha=165)
    arc_ring(outer, stops, 1000, 28, 46, 74, alpha=120)
    arc_ring(outer, stops, 1000, 28, 156, 90, alpha=110)
    icon = Image.alpha_composite(icon, outer)

    # 主环
    main = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(main, stops, 800, 210, -90, 330, alpha=255)
    glow = main.filter(ImageFilter.GaussianBlur(26))
    a = glow.split()[3].point(lambda v: int(v * 0.22))
    glow.putalpha(a)
    icon = Image.alpha_composite(icon, glow)
    icon = Image.alpha_composite(icon, main)

    # 缺口高光
    head = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(head)
    box = [CX - 800, CY - 800, CX + 800, CY + 800]
    d.arc(box, -90 + 330 - 9, -90 + 330, fill=(255, 255, 255, 255), width=210)
    icon = Image.alpha_composite(icon, head)

    # 内细环
    inner = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(inner, stops, 560, 18, -52, 112, alpha=150)
    arc_ring(inner, stops, 560, 18, 104, 104, alpha=130)
    icon = Image.alpha_composite(icon, inner)

    return icon.resize((FINAL, FINAL), Image.LANCZOS)


OUT = "/tmp/jarvis-icons"
os.makedirs(OUT, exist_ok=True)
for name, stops in PALETTES.items():
    build(stops, True).save(f"{OUT}/{name}-plate.png")
    build(stops, False).save(f"{OUT}/{name}-clear.png")
print("done", OUT)
