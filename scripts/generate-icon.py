#!/usr/bin/env python3
"""
Generate a native macOS multi-resolution AppIcon.icns for GithubRunner.

Uses Pillow (pure Python) so it runs identically on both Linux and macOS without
requiring Xcode or `iconutil`.

Usage:
    python3 scripts/generate-icon.py [--output Resources/AppIcon.icns] [--preview /tmp/app_icon_preview.png]
"""

from __future__ import annotations

import argparse
import io
import math
import struct
from pathlib import Path
from typing import List, Tuple

from PIL import Image, ImageChops, ImageDraw, ImageFilter


# Standard macOS .icns PNG chunk types and pixel dimensions
ICNS_SPECS: List[Tuple[bytes, int]] = [
    (b"icp4", 16),    # 16x16@1x
    (b"ic11", 32),    # 16x16@2x
    (b"icp5", 32),    # 32x32@1x
    (b"ic12", 64),    # 32x32@2x
    (b"icp6", 64),    # 64x64@1x
    (b"ic07", 128),   # 128x128@1x
    (b"ic13", 256),   # 128x128@2x
    (b"ic08", 256),   # 256x256@1x
    (b"ic14", 512),   # 256x256@2x
    (b"ic09", 512),   # 512x512@1x
    (b"ic10", 1024),  # 512x512@2x
]


def make_squircle_mask(size: int, margin: float, exponent: float = 4.8) -> Image.Image:
    """Create a smooth anti-aliased macOS continuous-corner squircle alpha mask."""
    cx = (size - 1) / 2.0
    cy = (size - 1) / 2.0
    radius = (size / 2.0) - margin
    inv_r = 1.0 / radius
    aa_width = 1.5 * inv_r  # ~1.5px smooth edge at 2048x2048

    # Precompute |x - cx|^p and |y - cy|^p for fast O(N^2) generation
    xs = [abs((x - cx) * inv_r) ** exponent for x in range(size)]
    ys = [abs((y - cy) * inv_r) ** exponent for y in range(size)]

    # Approximate radial distance near boundary: d_p = (x^p + y^p)^(1/p)
    # Near d_p == 1, d_p - 1 ≈ (x^p + y^p - 1) / p
    inv_exp = 1.0 / exponent
    low_thresh = 1.0 - aa_width * exponent
    high_thresh = 1.0 + aa_width * exponent

    buf = bytearray(size * size)
    idx = 0
    for yp in ys:
        for xp in xs:
            s = xp + yp
            if s <= low_thresh:
                buf[idx] = 255
            elif s >= high_thresh:
                buf[idx] = 0
            else:
                dist = (s - 1.0) * inv_exp
                alpha = 0.5 - (dist / (2.0 * aa_width))
                if alpha <= 0.0:
                    buf[idx] = 0
                elif alpha >= 1.0:
                    buf[idx] = 255
                else:
                    buf[idx] = int(alpha * 255.0 + 0.5)
            idx += 1

    return Image.frombytes("L", (size, size), bytes(buf))


def build_vertical_gradient(
    size: int,
    top_rgb: Tuple[int, int, int],
    mid_rgb: Tuple[int, int, int],
    bot_rgb: Tuple[int, int, int],
) -> Image.Image:
    """Create a smooth 3-stop vertical RGB gradient."""
    strip = Image.new("RGB", (1, size))
    px = strip.load()
    for y in range(size):
        t = y / max(size - 1, 1)
        if t < 0.5:
            u = t * 2.0
            c = tuple(int(top_rgb[i] * (1.0 - u) + mid_rgb[i] * u) for i in range(3))
        else:
            u = (t - 0.5) * 2.0
            c = tuple(int(mid_rgb[i] * (1.0 - u) + bot_rgb[i] * u) for i in range(3))
        px[0, y] = c
    return strip.resize((size, size), Image.Resampling.BILINEAR).convert("RGBA")


def radial_glow(
    size: int,
    center: Tuple[float, float],
    radius: float,
    color: Tuple[int, int, int],
    max_alpha: int,
) -> Image.Image:
    """Create a soft radial glow layer rendered at 1/4 resolution and smoothly upscaled."""
    small = size // 4
    img = Image.new("RGBA", (small, small), (0, 0, 0, 0))
    px = img.load()
    cx = center[0] * small
    cy = center[1] * small
    r = radius * small
    r2 = max(r * r, 1.0)

    for y in range(small):
        dy2 = (y - cy) ** 2
        for x in range(small):
            d2 = (x - cx) ** 2 + dy2
            if d2 < r2:
                t = 1.0 - math.sqrt(d2 / r2)
                # Smooth cubic falloff
                a = int(max_alpha * (t * t * (3.0 - 2.0 * t)))
                if a > 0:
                    px[x, y] = (color[0], color[1], color[2], a)

    return img.resize((size, size), Image.Resampling.BICUBIC)


def draw_rounded_polyline(
    draw: ImageDraw.ImageDraw,
    points: List[Tuple[float, float]],
    width: int,
    fill: Tuple[int, int, int, int],
) -> None:
    """Draw a thick polyline with crisp circular caps and joins."""
    draw.line(points, fill=fill, width=width, joint="curve")
    r = width / 2.0
    for x, y in points:
        draw.ellipse((x - r, y - r, x + r, y + r), fill=fill)


def render_master_icon(master_size: int = 2048) -> Image.Image:
    """Render the master 2048x2048 icon with macOS HIG proportions."""
    canvas = Image.new("RGBA", (master_size, master_size), (0, 0, 0, 0))

    # macOS Big Sur / Sonoma / Sequoia HIG icon grid:
    # 824x824 squircle inside 1024x1024 canvas -> ~100px margin at 1024 (200px at 2048)
    margin = master_size * (100.0 / 1024.0)
    squircle_mask = make_squircle_mask(master_size, margin=margin, exponent=4.8)

    # 1. Soft macOS Dock drop shadow beneath the squircle
    shadow_alpha = squircle_mask.point(lambda p: int(p * 0.42))
    shadow_layer = Image.new("RGBA", (master_size, master_size), (0, 0, 0, 0))
    shadow_solid = Image.new("RGBA", (master_size, master_size), (4, 6, 16, 255))
    shadow_solid.putalpha(shadow_alpha)
    shadow_offset_y = int(master_size * 0.022)
    shadow_layer.paste(shadow_solid, (0, shadow_offset_y))
    shadow_layer = shadow_layer.filter(ImageFilter.GaussianBlur(radius=master_size * 0.026))
    canvas = Image.alpha_composite(canvas, shadow_layer)

    # 2. Dark slate / indigo gradient body
    body = build_vertical_gradient(
        master_size,
        top_rgb=(36, 46, 86),     # Rich slate-indigo top
        mid_rgb=(21, 27, 52),     # Deep midnight slate center
        bot_rgb=(12, 16, 33),     # Deep obsidian-navy base
    )

    # Ambient top-left indigo glow & bottom-right cool teal-blue glow
    glow_tl = radial_glow(master_size, (0.30, 0.22), 0.56, (105, 130, 255), max_alpha=72)
    glow_br = radial_glow(master_size, (0.74, 0.78), 0.52, (38, 175, 225), max_alpha=54)
    body = Image.alpha_composite(body, glow_tl)
    body = Image.alpha_composite(body, glow_br)

    # Subtle glossy top-edge sheen inside the squircle
    sheen = radial_glow(master_size, (0.50, 0.08), 0.58, (255, 255, 255), max_alpha=28)
    body = Image.alpha_composite(body, sheen)

    # Subtle recessed inner dark plate for crisp contrast behind the glyph
    inner_plate_mask = make_squircle_mask(
        master_size,
        margin=margin + master_size * 0.036,
        exponent=4.8,
    )
    inner_plate = Image.new("RGBA", (master_size, master_size), (8, 12, 26, 70))
    inner_plate.putalpha(inner_plate_mask.point(lambda p: int(p * 70 / 255)))
    body = Image.alpha_composite(body, inner_plate)

    # 3. Inner rim highlight (bright top, subtle bottom)
    inner_rim_mask = make_squircle_mask(
        master_size,
        margin=margin + master_size * 0.0045,
        exponent=4.8,
    )
    rim_ring = ImageChops.subtract(squircle_mask, inner_rim_mask)
    rim_grad = build_vertical_gradient(
        master_size,
        top_rgb=(230, 240, 255),
        mid_rgb=(140, 165, 235),
        bot_rgb=(75, 105, 175),
    )
    # Modulate rim opacity so top edge gleams crisply and bottom edge stays subtle
    rim_alpha_grad = Image.new("L", (1, master_size))
    rpx = rim_alpha_grad.load()
    for y in range(master_size):
        t = y / max(master_size - 1, 1)
        a = int(115 * (1.0 - t) + 32 * t)
        rpx[0, y] = a
    rim_alpha_full = rim_alpha_grad.resize((master_size, master_size), Image.Resampling.BILINEAR)
    rim_combined_alpha = ImageChops.multiply(rim_ring, rim_alpha_full)
    rim_grad.putalpha(rim_combined_alpha)
    body = Image.alpha_composite(body, rim_grad)

    # 4. Centerpiece glyph: Terminal prompt chevron `>` + luminous local-runner lightning bolt
    s = master_size

    # Soft cyan-emerald aura behind the lightning bolt
    bolt_glow = radial_glow(master_size, (0.62, 0.50), 0.34, (56, 210, 248), max_alpha=92)
    body = Image.alpha_composite(body, bolt_glow)

    # Glyph shadow layer for crisp elevation
    glyph_shadow = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    gs_draw = ImageDraw.Draw(glyph_shadow)

    # Terminal chevron `>` coordinates (left-of-center)
    chevron_pts = [
        (s * 0.255, s * 0.365),
        (s * 0.395, s * 0.500),
        (s * 0.255, s * 0.635),
    ]
    chevron_width = int(s * 0.068)

    # Lightning bolt polygon (right-of-center, bold & geometric for legibility at 16px)
    bolt_pts = [
        (s * 0.640, s * 0.235),  # top apex
        (s * 0.455, s * 0.525),  # left mid outer
        (s * 0.585, s * 0.525),  # inner waist
        (s * 0.515, s * 0.765),  # bottom apex
        (s * 0.745, s * 0.455),  # right mid outer
        (s * 0.610, s * 0.455),  # upper inner waist
    ]

    # Subtle terminal underscore accent under chevron
    underscore_pts = [
        (s * 0.258, s * 0.720),
        (s * 0.392, s * 0.720),
    ]
    underscore_width = int(s * 0.044)

    # Draw shadow for glyph
    shadow_fill = (4, 8, 22, 165)
    draw_rounded_polyline(gs_draw, chevron_pts, chevron_width, shadow_fill)
    draw_rounded_polyline(gs_draw, underscore_pts, underscore_width, shadow_fill)
    gs_draw.polygon(bolt_pts, fill=shadow_fill)

    glyph_shadow_shifted = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    glyph_shadow_shifted.paste(glyph_shadow, (0, int(s * 0.018)))
    glyph_shadow_shifted = glyph_shadow_shifted.filter(ImageFilter.GaussianBlur(radius=s * 0.018))
    body = Image.alpha_composite(body, glyph_shadow_shifted)

    # Draw crisp terminal chevron & underscore with cool silver-slate gradient
    chevron_mask = Image.new("L", (s, s), 0)
    cm_draw = ImageDraw.Draw(chevron_mask)
    draw_rounded_polyline(cm_draw, chevron_pts, chevron_width, 255)

    chevron_fill = build_vertical_gradient(
        s,
        top_rgb=(244, 248, 255),
        mid_rgb=(210, 224, 248),
        bot_rgb=(162, 184, 226),
    )
    chevron_fill.putalpha(chevron_mask)
    body = Image.alpha_composite(body, chevron_fill)

    underscore_mask = Image.new("L", (s, s), 0)
    um_draw = ImageDraw.Draw(underscore_mask)
    draw_rounded_polyline(um_draw, underscore_pts, underscore_width, 255)
    underscore_fill = Image.new("RGBA", (s, s), (125, 165, 235, 220))
    underscore_fill.putalpha(underscore_mask.point(lambda p: int(p * 215 / 255)))
    body = Image.alpha_composite(body, underscore_fill)

    # Draw luminous electric cyan -> emerald lightning bolt
    bolt_mask = Image.new("L", (s, s), 0)
    bm_draw = ImageDraw.Draw(bolt_mask)
    bm_draw.polygon(bolt_pts, fill=255)

    bolt_fill = build_vertical_gradient(
        s,
        top_rgb=(125, 240, 255),   # Bright electric sky top
        mid_rgb=(56, 205, 245),    # Crisp cyan center
        bot_rgb=(42, 218, 162),    # Vibrant runner-green emerald bottom
    )
    # Add a subtle white top highlight on the upper facet of the bolt
    bolt_highlight = radial_glow(s, (0.61, 0.30), 0.24, (255, 255, 255), max_alpha=115)
    bolt_fill = Image.alpha_composite(bolt_fill, bolt_highlight)
    bolt_fill.putalpha(bolt_mask)
    body = Image.alpha_composite(body, bolt_fill)

    # Clip completed icon body to the macOS squircle silhouette
    body.putalpha(squircle_mask)
    canvas = Image.alpha_composite(canvas, body)
    return canvas


def encode_icns(master: Image.Image) -> bytes:
    """Pack all standard macOS PNG icon chunks into a valid .icns binary."""
    chunks: List[bytes] = []
    for chunk_type, px_size in ICNS_SPECS:
        resized = master.resize((px_size, px_size), Image.Resampling.LANCZOS)
        buf = io.BytesIO()
        resized.save(buf, format="PNG", optimize=True)
        png_data = buf.getvalue()
        chunk_len = 8 + len(png_data)
        chunks.append(chunk_type + struct.pack(">I", chunk_len) + png_data)

    total_len = 8 + sum(len(c) for c in chunks)
    return b"icns" + struct.pack(">I", total_len) + b"".join(chunks)


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Resources/AppIcon.icns for GithubRunner.")
    parser.add_argument(
        "--output",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "Resources" / "AppIcon.icns",
        help="Destination path for AppIcon.icns",
    )
    parser.add_argument(
        "--preview",
        type=Path,
        default=None,
        help="Optional path to save a 1024x1024 PNG preview",
    )
    args = parser.parse_args()

    master = render_master_icon(master_size=2048)

    args.output.parent.mkdir(parents=True, exist_ok=True)
    icns_bytes = encode_icns(master)
    args.output.write_bytes(icns_bytes)
    print(f"Wrote {args.output} ({len(icns_bytes):,} bytes, {len(ICNS_SPECS)} resolutions)")

    if args.preview is not None:
        args.preview.parent.mkdir(parents=True, exist_ok=True)
        preview = master.resize((1024, 1024), Image.Resampling.LANCZOS)
        preview.save(args.preview, format="PNG", optimize=True)
        print(f"Wrote preview {args.preview}")


if __name__ == "__main__":
    main()
