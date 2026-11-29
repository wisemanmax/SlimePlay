#!/usr/bin/env python3
"""Draws SlimePlay's app icons and writes the iOS, macOS and tvOS asset catalogs.

Original artwork (a slime-green drop with a play mark on a dark violet field), no third-party marks.
Usage: python3 scripts/make-icons.py      (needs Pillow: pip3 install pillow)
Re-run after changing colours below; replace the PNGs by hand if you design a real icon.
"""
import json
import math
import os

from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BG_TOP = (40, 18, 72)
BG_BOTTOM = (8, 6, 16)
SLIME = (124, 255, 79)
SLIME_DARK = (46, 170, 40)
INFO = {"author": "xcode", "version": 1}


def background(w, h):
    img = Image.new("RGB", (w, h))
    px = img.load()
    for y in range(h):
        t = y / max(h - 1, 1)
        row = tuple(int(BG_TOP[i] * (1 - t) + BG_BOTTOM[i] * t) for i in range(3))
        for x in range(w):
            px[x, y] = row
    return img.convert("RGBA")


def drop_layer(w, h, scale=0.62):
    """Transparent layer with the slime drop and a play mark, centred."""
    ss = 2  # supersample for smooth edges
    W, H = w * ss, h * ss
    size = min(W, H) * scale
    cx, cy = W / 2, H / 2 + size * 0.12
    r = size * 0.36
    apex = (cx, cy - size * 0.62)
    d = cy - apex[1]
    theta = math.acos(r / d)  # tangent angle from the circle centre
    pts = [apex]
    start = -math.pi / 2 + theta
    end = 3 * math.pi / 2 - theta
    for i in range(241):
        a = start + (end - start) * i / 240
        pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    mask = Image.new("L", (W, H), 0)
    ImageDraw.Draw(mask).polygon(pts, fill=255)

    layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    # Soft shadow
    shadow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    shadow.paste((0, 0, 0, 140), (0, int(size * 0.04)), mask)
    layer = Image.alpha_composite(layer, shadow.filter(ImageFilter.GaussianBlur(size * 0.04)))
    # Body with a vertical gradient (light top, deeper bottom)
    body = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    bp = ImageDraw.Draw(body)
    top, bottom = int(apex[1]), int(cy + r)
    for y in range(top, bottom + 1):
        t = (y - top) / max(bottom - top, 1)
        c = tuple(int(SLIME[i] * (1 - t * 0.55) + SLIME_DARK[i] * t * 0.55) for i in range(3))
        bp.line([(0, y), (W, y)], fill=c + (255,))
    clipped = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    clipped.paste(body, (0, 0), mask)
    layer = Image.alpha_composite(layer, clipped)
    # Glossy highlight, clipped to the drop
    gloss = Image.new("L", (W, H), 0)
    ImageDraw.Draw(gloss).ellipse([cx - r * 0.62, cy - r * 0.95, cx - r * 0.18, cy - r * 0.45], fill=150)
    gloss = gloss.filter(ImageFilter.GaussianBlur(r * 0.06))
    gloss = Image.composite(gloss, Image.new("L", (W, H), 0), mask)
    white = Image.new("RGBA", (W, H), (255, 255, 255, 0))
    white.putalpha(gloss)
    layer = Image.alpha_composite(layer, white)
    # Play mark
    pd = ImageDraw.Draw(layer)
    t = r * 0.62
    ox = cx + t * 0.08
    pd.polygon([(ox - t * 0.42, cy - t * 0.55), (ox - t * 0.42, cy + t * 0.55), (ox + t * 0.55, cy)],
               fill=(22, 12, 40, 255))
    return layer.resize((w, h), Image.LANCZOS)


def save(img, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.save(path)


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f, indent=2)


def flat_icon(n):
    return Image.alpha_composite(background(n, n), drop_layer(n, n)).convert("RGB")


def ios():
    base = os.path.join(ROOT, "Platforms/iOS/Assets.xcassets")
    write_json(os.path.join(base, "Contents.json"), {"info": INFO})
    icon = os.path.join(base, "AppIcon.appiconset")
    save(flat_icon(1024), os.path.join(icon, "icon-1024.png"))
    write_json(os.path.join(icon, "Contents.json"), {
        "images": [{"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
        "info": INFO})


def mac():
    base = os.path.join(ROOT, "Platforms/macOS/Assets.xcassets")
    write_json(os.path.join(base, "Contents.json"), {"info": INFO})
    icon = os.path.join(base, "AppIcon.appiconset")
    images = []
    master = flat_icon(1024)
    for pt in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = pt * scale
            name = f"mac-{pt}@{scale}x.png"
            # macOS icons sit inside a rounded square with some margin
            canvas = Image.new("RGBA", (px, px), (0, 0, 0, 0))
            inner = int(px * 0.8)
            mask = Image.new("L", (inner, inner), 0)
            ImageDraw.Draw(mask).rounded_rectangle([0, 0, inner - 1, inner - 1], radius=int(inner * 0.225), fill=255)
            canvas.paste(master.resize((inner, inner), Image.LANCZOS), ((px - inner) // 2, (px - inner) // 2), mask)
            save(canvas, os.path.join(icon, name))
            images.append({"filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{pt}x{pt}"})
    write_json(os.path.join(icon, "Contents.json"), {"images": images, "info": INFO})


def tvos():
    base = os.path.join(ROOT, "Platforms/tvOS/Assets.xcassets")
    write_json(os.path.join(base, "Contents.json"), {"info": INFO})
    brand = os.path.join(base, "App Icon & Top Shelf Image.brandassets")
    write_json(os.path.join(brand, "Contents.json"), {
        "assets": [
            {"filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
            {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
            {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
            {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
        ],
        "info": INFO})

    def stack(name, w, h, scales):
        root = os.path.join(brand, name)
        write_json(os.path.join(root, "Contents.json"), {
            "info": INFO, "layers": [{"filename": "Front.imagestacklayer"}, {"filename": "Back.imagestacklayer"}]})
        for layer_name, draw in (("Front", lambda W, H: drop_layer(W, H, 0.7)), ("Back", lambda W, H: background(W, H))):
            layer_dir = os.path.join(root, f"{layer_name}.imagestacklayer")
            write_json(os.path.join(layer_dir, "Contents.json"), {"info": INFO})
            images = []
            for s in scales:
                file = f"{layer_name.lower()}@{s}x.png"
                img = draw(w * s, h * s)
                if layer_name == "Back":
                    img = img.convert("RGB")
                save(img, os.path.join(layer_dir, "Content.imageset", file))
                images.append({"filename": file, "idiom": "tv", "scale": f"{s}x"})
            write_json(os.path.join(layer_dir, "Content.imageset", "Contents.json"), {"images": images, "info": INFO})

    stack("App Icon - App Store.imagestack", 1280, 768, [1])
    stack("App Icon.imagestack", 400, 240, [1, 2])

    for name, w, h in (("Top Shelf Image.imageset", 1920, 720), ("Top Shelf Image Wide.imageset", 2320, 720)):
        images = []
        for s in (1, 2):
            file = f"topshelf@{s}x.png"
            img = Image.alpha_composite(background(w * s, h * s), drop_layer(w * s, h * s, 0.55)).convert("RGB")
            save(img, os.path.join(brand, name, file))
            images.append({"filename": file, "idiom": "tv", "scale": f"{s}x"})
        write_json(os.path.join(brand, name, "Contents.json"), {"images": images, "info": INFO})


if __name__ == "__main__":
    ios()
    mac()
    tvos()
    print("Icons written to Platforms/*/Assets.xcassets")
