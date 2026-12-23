#!/usr/bin/env python3
"""JARVIS 鸿蒙图标 v2：透明底 + 多层次圆环。
- 外层：细断环，低透明度，制造纵深
- 中层：主光环，锥形渐变 + 缺口 + 高光，负责“在转”的感觉
- 内层：细环，反向渐变，补层次
没有底板、没有文字、没有多余元素。
"""
import math
from PIL import Image, ImageDraw, ImageFilter

SIZE = 4096
FINAL = 1024
CX = CY = SIZE // 2

# 蓝 -> 靛 -> 紫 -> 青
STOPS = [
    (0.00, (0, 229, 255)),
    (0.40, (10, 132, 255)),
    (0.75, (47, 107, 255)),
    (1.00, (0, 229, 255)),
]


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))


def color_at(t, reverse=False):
    t = t % 1.0
    if reverse:
        t = 1.0 - t
    for i in range(len(STOPS) - 1):
        t0, c0 = STOPS[i]
        t1, c1 = STOPS[i + 1]
        if t0 <= t <= t1:
            return lerp(c0, c1, (t - t0) / (t1 - t0))
    return STOPS[-1][1]


def arc_ring(layer, radius, thickness, start, sweep, alpha=255, reverse=False):
    """画一段带渐变和圆头的圆环。角度 0=3 点钟，顺时针。"""
    draw = ImageDraw.Draw(layer)
    box = [CX - radius, CY - radius, CX + radius, CY + radius]
    steps = max(2, int(sweep * 2))
    for i in range(steps):
        a0 = start + i * 0.5
        a1 = a0 + 0.55
        c = color_at((i * 0.5) / sweep, reverse)
        draw.arc(box, a0, a1, fill=(c[0], c[1], c[2], alpha), width=thickness)
    mid = radius - thickness / 2
    for ang, t in ((start, 0.0), (start + sweep, 1.0)):
        rad = math.radians(ang)
        px = CX + mid * math.cos(rad)
        py = CY + mid * math.sin(rad)
        c = color_at(t, reverse)
        draw.ellipse(
            [px - thickness / 2, py - thickness / 2, px + thickness / 2, py + thickness / 2],
            fill=(c[0], c[1], c[2], alpha),
        )


def plate():
    """深色渐变底板：给图标一个稳的对比，小尺寸更清楚"""
    bg = Image.new("RGBA", (SIZE, SIZE), (6, 8, 14, 255))
    d = ImageDraw.Draw(bg)
    for i in range(160):
        t = i / 159
        r = int(SIZE * 0.8 * (1 - t))
        c = (int(10 + 14 * t), int(14 + 22 * t), int(26 + 44 * t), 255)
        d.ellipse([CX - r, CY - r, CX + r, CY + r], fill=c)
    return bg


def main():
    # 底板 + 透明两版都留，默认用底板版
    icon = plate()

    # ── 外层：三段细断环 ──
    outer = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(outer, 1760, 34, -90, 90, alpha=170)
    arc_ring(outer, 1760, 34, 46, 74, alpha=110, reverse=True)
    arc_ring(outer, 1760, 34, 156, 90, alpha=100)
    icon = Image.alpha_composite(icon, outer)

    # ── 中层：主光环（缺口 + 高光）──
    main = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(main, 1450, 330, -90, 330, alpha=255)

    # 主环外发光：压低强度，只留一圈薄光，不再发灰
    glow = main.filter(ImageFilter.GaussianBlur(40))
    a = glow.split()[3].point(lambda v: int(v * 0.16))
    glow.putalpha(a)
    a2 = None
    icon = Image.alpha_composite(icon, glow)
    icon = Image.alpha_composite(icon, main)

    # 缺口尽头的高光
    head = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(head)
    box = [CX - 1450, CY - 1450, CX + 1450, CY + 1450]
    draw.arc(box, -90 + 330 - 9, -90 + 330, fill=(255, 255, 255, 255), width=330)
    icon = Image.alpha_composite(icon, head)

    # ── 内层：两段细环，反向渐变 ──
    inner = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    arc_ring(inner, 1030, 26, -52, 112, alpha=150, reverse=True)
    arc_ring(inner, 1030, 26, 104, 104, alpha=130)
    icon = Image.alpha_composite(icon, inner.filter(ImageFilter.GaussianBlur(1.0)))

    # ── 细节：外圈极细描边 + 主环内侧亮边 ──
    detail = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(detail)
    rim = [CX - 1180, CY - 1180, CX + 1180, CY + 1180]
    d.arc(rim, -80, -80 + 320, fill=(220, 245, 255, 110), width=26)
    icon = Image.alpha_composite(icon, detail)

    # ── 输出 ──
    out = icon.resize((FINAL, FINAL), Image.LANCZOS)
    paths = [
        "src/AppScope/resources/base/media/app_icon.png",
        "src/entry/src/main/resources/base/media/icon.png",
        "assets/icon-ring-1024.png",
    ]
    for path in paths:
        out.save(path, "PNG", optimize=True)
        print("wrote", path)


if __name__ == "__main__":
    main()
