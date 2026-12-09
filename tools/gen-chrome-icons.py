#!/usr/bin/env python3
"""Regenerate the nns-app Chrome extension icons.

Mark: a gradient shield (the exit/trust boundary) with a white tunnel
connection (entry node + route) across it. Rendered at 512px with
supersampling, then downscaled with Lanczos so the 16px toolbar icon stays
crisp.

Requires the bundled Pillow and numpy. Output: chrome/icons/icon{16,32,48,128,512}.png
"""
import pathlib

import numpy as np
from PIL import Image, ImageDraw

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "chrome" / "icons"
SIZE = 512

TOP = (86, 148, 255)    # bright blue
BOTTOM = (9, 32, 76)    # deep navy
WHITE = (255, 255, 255, 255)


def build_shield_mask():
    mask = Image.new("L", (SIZE, SIZE), 0)
    draw = ImageDraw.Draw(mask)
    # Semicircular top.
    draw.pieslice([48, 22, 464, 438], start=180, end=360, fill=255)
    # Tapering body.
    draw.polygon([(48, 230), (256, 486), (464, 230)], fill=255)
    # Rounded tip.
    draw.ellipse([232, 462, 280, 510], fill=255)
    # Smooth the shoulder joints where arc meets the body.
    draw.ellipse([20, 202, 76, 258], fill=255)
    draw.ellipse([436, 202, 492, 258], fill=255)
    return mask


def build_master():
    yy, xx = np.mgrid[0:SIZE, 0:SIZE]
    t = ((xx + yy) / (2 * (SIZE - 1)))[..., None]
    rgb = (np.array(TOP) * (1 - t) + np.array(BOTTOM) * t).astype(np.uint8)
    alpha = np.asarray(build_shield_mask(), dtype=np.uint8)[..., None]
    img = Image.fromarray(np.concatenate([rgb, alpha], axis=2), mode="RGBA")

    draw = ImageDraw.Draw(img)
    # Tunnel route: entry node on the left, band across the shield.
    line_y = 318
    node = (158, line_y)
    draw.ellipse(
        [node[0] - 52, node[1] - 52, node[0] + 52, node[1] + 52], fill=WHITE
    )
    draw.line([(206, line_y), (384, line_y)], fill=WHITE, width=60)
    draw.ellipse([354, line_y - 30, 414, line_y + 30], fill=WHITE)
    return img


def main():
    master = build_master()
    OUT.mkdir(parents=True, exist_ok=True)
    for size in (512, 128, 48, 32, 16):
        icon = master if size == SIZE else master.resize((size, size), Image.LANCZOS)
        path = OUT / f"icon{size}.png"
        icon.save(path)
        print(f"wrote {path}")


if __name__ == "__main__":
    main()
