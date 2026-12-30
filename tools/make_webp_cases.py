"""Make tests/data/webp: lossless WebP files written by libwebp (through
Pillow), each with its 8-bit RGBA pixels as libwebp decodes them.

The images are chosen to drive every part of VP8L: tiny and odd sizes,
2-, 4-, 16- and 256-colour images (colour indexing, with pixels bundled
8, 4, 2 and 1 to a byte), gradients and noise (the predictor and colour
transforms, the colour cache, groups of prefix codes), alpha (kept "exact"
under alpha 0, or not), every compression method 0 to 6, and the extended
container (VP8X, with ICC and EXIF chunks to skip). Then the files that must
be refused: an animation, damage to the container.

expected.txt: "NAME ok" (NAME.rgba holds the pixels) or "NAME refused".

    python3 -I tools/make_webp_cases.py tests/data/webp   (needs Pillow with WebP)
"""
import io, os, random, struct, sys
from PIL import Image

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
lines = []
rng = random.Random(2026)


def save(name, im, **opts):
    buf = io.BytesIO()
    im.save(buf, "WEBP", lossless=True, **opts)
    data = buf.getvalue()
    assert data[12:16] in (b"VP8L", b"VP8X"), name
    ok(name, data)


def ok(name, data):
    with open(os.path.join(out, name + ".webp"), "wb") as f:
        f.write(data)
    rgba = Image.open(io.BytesIO(data)).convert("RGBA")
    with open(os.path.join(out, name + ".rgba"), "wb") as f:
        f.write(rgba.tobytes())
    lines.append(name + " ok")


def refused(name, data):
    with open(os.path.join(out, name + ".webp"), "wb") as f:
        f.write(data)
    lines.append(name + " refused")


def noise(w, h, mode="RGBA", levels=256):
    im = Image.new(mode, (w, h))
    n = len(mode)
    px = [tuple(rng.randrange(levels) * (255 // max(1, levels - 1)) for _ in range(n)) for _ in range(w * h)]
    im.putdata([p[0] for p in px] if n == 1 else px)
    return im


def gradient(w, h, alpha=False):
    im = Image.new("RGBA", (w, h))
    im.putdata([(x * 255 // max(1, w - 1), y * 255 // max(1, h - 1), (x + y) * 3 % 256,
                 (x * 7 + y * 5) % 256 if alpha else 255)
                for y in range(h) for x in range(w)])
    return im


def palette(w, h, colours):
    cols = [(rng.randrange(256), rng.randrange(256), rng.randrange(256), 255) for _ in range(colours)]
    im = Image.new("RGBA", (w, h))
    im.putdata([cols[(x // 3 + y // 2 + rng.randrange(2)) % colours] for y in range(h) for x in range(w)])
    return im


def photo():
    """A real photograph, from the JPEG test data, if one is there."""
    d = os.path.join(os.path.dirname(out.rstrip("/")), "jpeg")
    for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
        if f.endswith(".jpg"):
            try:
                im = Image.open(os.path.join(d, f)).convert("RGB")
            except Exception:
                continue
            if im.width >= 64 and im.height >= 64:
                return im
    return gradient(97, 61)


# Sizes, at every method.
for w, h in [(1, 1), (1, 7), (7, 1), (2, 2), (3, 5), (16, 16), (17, 9), (33, 31)]:
    save(f"noise_{w}x{h}", noise(w, h))
    save(f"grad_{w}x{h}", gradient(w, h, alpha=(w * h) % 2 == 1))
for m in range(7):
    save(f"grad_m{m}", gradient(61, 47), method=m)
    save(f"alpha_m{m}", gradient(45, 29, alpha=True), method=m)
    save(f"photo_m{m}", photo(), method=m)
for q in (0, 25, 50, 75, 100):
    save(f"photo_q{q}", photo(), quality=q)
    save(f"noise16_q{q}", noise(40, 40, "RGB", 16), quality=q)

# Colour indexing: bundled 8, 4, 2 and 1 to a pixel.
for colours in (2, 3, 4, 5, 16, 17, 200, 256):
    for w in (1, 5, 13, 64):
        save(f"pal{colours}_w{w}", palette(w, 11, colours))

# Alpha: exact keeps the colour under alpha 0.
a = gradient(40, 30, alpha=True)
px = a.load()
for y in range(30):
    for x in range(0, 40, 3):
        px[x, y] = (x, y, 99, 0)
save("alpha_exact", a, exact=True)
save("alpha_not_exact", a, exact=False)
save("grey", noise(31, 23, "L"))
save("grey_alpha", noise(31, 23, "LA"))
save("one_colour", Image.new("RGBA", (50, 40), (10, 200, 30, 128)))
save("big_noise", noise(160, 120, "RGB", 64), method=4)
save("big_photo", photo().resize((320, 240)), method=6, quality=100)
save("wide", gradient(2000, 3))
save("tall", gradient(3, 2000))

# The extended container, with chunks to step over.
save("icc", gradient(20, 20), icc_profile=b"\0" * 37)
save("exif", gradient(21, 20, alpha=True), exif=b"Exif\0\0" + b"\1" * 25)

# An animation: Decode draws its first frame. (Its frames are tested in
# tests/data/webp_animation, from make_webp_animation_cases.py.)
buf = io.BytesIO()
gradient(16, 16).save(buf, "WEBP", lossless=True, save_all=True,
                      append_images=[noise(16, 16)], duration=100)
ok("animated", buf.getvalue())

# Refused: a damaged container. (Lossy files are in tests/data/webp_lossy,
# from make_webp_lossy_cases.py.)
good = open(os.path.join(out, "grad_m4.webp"), "rb").read()
refused("not_riff", b"RIFX" + good[4:])
refused("not_webp", good[:8] + b"WEBQ" + good[12:])
refused("cut_header", good[:18])
refused("cut_chunk", good[:40])
refused("bad_signature", good[:20] + b"\x2e" + good[21:])
refused("bad_version", good[:24] + bytes([good[24] | 0x20]) + good[25:])
refused("chunk_past_riff", good[:16] + struct.pack("<I", len(good)) + good[20:])

with open(os.path.join(out, "expected.txt"), "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "files")
