"""Make tests/data/webp_animation: animated WebP files, each with every
frame of its animation as libwebp's animation decoder (WebPAnimDecoder,
through Pillow) draws it on the canvas, 8-bit RGBA.

The files are put together here, chunk by chunk, from frames Pillow encodes
as still WebPs (lossless or lossy, with alpha or without), so that every
choice the format has is reached: frames anywhere on the canvas (at even
offsets), blended or not, disposed of or not, of any duration; loop counts;
libwebp's key frames (a frame that covers the canvas, one after a frame
cleared away); chunks the decoder passes over; an ANMF whose own size
disagrees with its bitstream's (libwebp keeps the bitstream's). Then a few
animations written by Pillow's own encoder (libwebp's WebPAnimEncoder),
which crops frames to what changed and chooses blending and disposal
itself. Last, files that must be refused.

For each case NAME: NAME.webp, then for one drawn NAME.frames (every
frame's pixels, one after another) and NAME.info ("loops N", then one line
per frame: "LEFT TOP WIDTH HEIGHT DURATION BLEND DISPOSAL", BLEND and
DISPOSAL 0 or 1). expected.txt: "NAME ok" or "NAME refused".

    python3 -I tools/make_webp_animation_cases.py tests/data/webp_animation
        (needs Pillow with WebP)
"""
import io, os, random, struct, sys
from PIL import Image, ImageDraw

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rng = random.Random(2010)
lines = []


def chunk(tag, payload):
    return tag + struct.pack("<I", len(payload)) + payload + (b"\0" if len(payload) % 2 else b"")


def le24(v):
    return struct.pack("<I", v)[:3]


def still_chunks(img, lossless, quality=80):
    """The image chunks (ALPH and VP8, or VP8L) of a still WebP of img."""
    b = io.BytesIO()
    img.save(b, "WEBP", lossless=lossless, quality=quality, exact=True, method=rng.randrange(7))
    d = b.getvalue()
    p, body = 12, b""
    while p < len(d):
        t, n = d[p:p + 4], struct.unpack("<I", d[p + 4:p + 8])[0]
        if t in (b"ALPH", b"VP8 ", b"VP8L"):
            body += d[p:p + 8 + n + (n & 1)]
        p += 8 + n + (n & 1)
    return body


def anmf(x, y, w, h, duration, blend, dispose, body):
    flags = (0 if blend else 2) | (1 if dispose else 0)
    return chunk(b"ANMF", le24(x // 2) + le24(y // 2) + le24(w - 1) + le24(h - 1) + le24(duration)
                 + bytes([flags]) + body)


def animation(cw, ch, frames, loops=0, bg=0xFFFFFFFF, between=b""):
    vp8x = chunk(b"VP8X", bytes([2 | 16, 0, 0, 0]) + le24(cw - 1) + le24(ch - 1))
    anim = chunk(b"ANIM", struct.pack("<IH", bg, loops))
    body = b"WEBP" + vp8x + between + anim + b"".join(frames)
    return b"RIFF" + struct.pack("<I", len(body)) + body


def bitstream_size(body):
    """A frame's size as its bitstream gives it."""
    p = 0
    while p < len(body):
        t, n = body[p:p + 4], struct.unpack("<I", body[p + 4:p + 8])[0]
        d = body[p + 8:p + 8 + n]
        if t == b"VP8L":
            b = int.from_bytes(d[1:5], "little")
            return 1 + (b & 0x3FFF), 1 + (b >> 14 & 0x3FFF)
        if t == b"VP8 ":
            return (d[6] | d[7] << 8) & 0x3FFF, (d[8] | d[9] << 8) & 0x3FFF
        p += 8 + n + (n & 1)
    raise ValueError("no bitstream")


def info_of(data):
    """The loop count and each frame's line, read from the file's chunks."""
    p, loops, rows = 12, 0, []
    while p + 8 <= len(data):
        t, n = data[p:p + 4], struct.unpack("<I", data[p + 4:p + 8])[0]
        d = data[p + 8:p + 8 + n]
        if t == b"ANIM":
            loops = d[4] | d[5] << 8
        elif t == b"ANMF":
            x, y = 2 * int.from_bytes(d[0:3], "little"), 2 * int.from_bytes(d[3:6], "little")
            dur, flags = int.from_bytes(d[12:15], "little"), d[15]
            w, h = bitstream_size(d[16:])
            rows.append(f"{x} {y} {w} {h} {dur} {0 if flags & 2 else 1} {flags & 1}")
        p += 8 + n + (n & 1)
    return loops, rows


def save(name, data, refused=False):
    with open(os.path.join(out, name + ".webp"), "wb") as f:
        f.write(data)
    if refused:
        try:
            im = Image.open(io.BytesIO(data))
            for i in range(im.n_frames):
                im.seek(i)
                im.load()
        except Exception:
            pass
        else:
            raise SystemExit(name + ": libwebp reads a file that is meant to be refused")
        lines.append(name + " refused")
        return
    im = Image.open(io.BytesIO(data))
    assert im.mode == "RGBA", (name, im.mode)
    loops, rows = info_of(data)
    assert im.n_frames == len(rows), name
    frames = b""
    for i in range(im.n_frames):
        im.seek(i)
        frames += im.tobytes()
        assert im.info.get("duration", 0) == int(rows[i].split()[4]), name
    with open(os.path.join(out, name + ".frames"), "wb") as f:
        f.write(frames)
    with open(os.path.join(out, name + ".info"), "w") as f:
        f.write(f"loops {loops}\n" + "".join(r + "\n" for r in rows))
    lines.append(name + " ok")


def picture(w, h, alpha):
    """Noise, a gradient, shapes; with alpha 0, 255 and between."""
    kind = rng.randrange(4)
    im = Image.new("RGBA", (w, h))
    px = im.load()
    for y in range(h):
        for x in range(w):
            if kind == 0:
                c = tuple(rng.randrange(256) for _ in range(3))
            elif kind == 1:
                c = (x * 255 // max(w - 1, 1), y * 255 // max(h - 1, 1), (x + y) * 7 % 256)
            else:
                c = ((x // 4 + y // 4) % 2 * 200, 90, 30 + kind * 40)
            a = 255
            if alpha:
                a = rng.choice([0, 255, rng.randrange(256), (x * 37 + y * 11) % 256])
            px[x, y] = c + (a,)
    if kind == 3:
        ImageDraw.Draw(im).ellipse((0, 0, w - 1, h - 1), fill=(250, 220, 0, 255 if not alpha else 160))
    return im


# ------------------------------------------------------------- random cases
for n in range(70):
    cw, ch = rng.choice([(1, 1), (2, 3), (17, 9), (32, 32), (40, 24), (64, 48), (33, 65)])
    frames = []
    for k in range(rng.randint(1, 6)):
        x = rng.randrange(0, cw, 2) if cw > 1 else 0
        y = rng.randrange(0, ch, 2) if ch > 1 else 0
        w, h = rng.randint(1, cw - x), rng.randint(1, ch - y)
        if rng.random() < 0.25:
            x, y, w, h = 0, 0, cw, ch
        alpha = rng.random() < 0.6
        lossless = rng.random() < 0.5
        body = still_chunks(picture(w, h, alpha), lossless, rng.choice([5, 50, 90, 100]))
        frames.append(anmf(x, y, w, h, rng.choice([0, 40, 100, 1000, 2**24 - 1]),
                           rng.random() < 0.6, rng.random() < 0.4, body))
    save(f"random_{n:02}", animation(cw, ch, frames, loops=rng.choice([0, 1, 3, 65535])))

# -------------------------------------------------------------- particular
red = Image.new("RGBA", (8, 8), (255, 0, 0, 255))
half = Image.new("RGBA", (8, 8), (0, 0, 255, 100))
clear = Image.new("RGBA", (8, 8), (0, 255, 0, 0))
L = lambda im: still_chunks(im, True)

#  Blending over a colour, over transparency, and an alpha of 0.
save("blend_over", animation(16, 16, [anmf(0, 0, 8, 8, 100, True, False, L(red)),
                                      anmf(4, 4, 8, 8, 100, True, False, L(half)),
                                      anmf(8, 0, 8, 8, 100, True, False, L(clear))]))
#  The same frames, not blended: each replaces what is under it.
save("no_blend", animation(16, 16, [anmf(0, 0, 8, 8, 100, True, False, L(red)),
                                    anmf(4, 4, 8, 8, 100, False, False, L(half)),
                                    anmf(8, 0, 8, 8, 100, False, False, L(clear))]))
#  A key frame: the canvas cleared by a disposed key frame, then blended
#  over it (libwebp does not blend there, so the colours stay exact).
save("key_after_dispose", animation(16, 16, [anmf(2, 2, 8, 8, 100, True, True, L(red)),
                                             anmf(4, 4, 8, 8, 100, True, False, L(half))]))
#  Not a key frame: the disposed frame was neither key nor full.
save("not_key", animation(16, 16, [anmf(0, 0, 8, 8, 100, True, False, L(red)),
                                   anmf(8, 8, 8, 8, 100, True, True, L(red)),
                                   anmf(4, 4, 8, 8, 100, True, False, L(half))]))
#  A full frame with alpha, not blended: a key frame.
save("full_no_blend", animation(8, 8, [anmf(0, 0, 8, 8, 100, True, False, L(red)),
                                       anmf(0, 0, 8, 8, 100, False, False, L(half))]))
#  A full frame with alpha, blended: not a key frame.
save("full_blend", animation(8, 8, [anmf(0, 0, 8, 8, 100, True, False, L(red)),
                                    anmf(0, 0, 8, 8, 100, True, False, L(half))]))
#  Lossy frames, with and without alpha, filtered alpha.
save("lossy_frames", animation(24, 24, [anmf(0, 0, 24, 24, 50, True, False,
                                             still_chunks(picture(24, 24, False), False, 70)),
                                        anmf(2, 4, 16, 16, 50, True, True,
                                             still_chunks(picture(16, 16, True), False, 30)),
                                        anmf(6, 6, 18, 18, 50, False, False,
                                             still_chunks(picture(18, 18, True), False, 95))]))
#  Chunks to pass over: before ANIM, between frames and after them.
save("other_chunks", animation(8, 8, [anmf(0, 0, 8, 8, 10, True, False, L(red)),
                                      chunk(b"XYZW", b"abc"),
                                      anmf(2, 2, 4, 4, 10, True, False, L(half.crop((0, 0, 4, 4)))),
                                      chunk(b"EXIF", b"Exif\0\0" + bytes(9)),
                                      chunk(b"XMP ", b"<x/>")],
                             between=chunk(b"ICCP", bytes(10))))
#  An ANMF that says 6 x 6 over a 4 x 4 bitstream: drawn 4 x 4.
save("size_disagrees", animation(8, 8, [anmf(0, 0, 8, 8, 10, True, False, L(red)),
                                        anmf(2, 2, 6, 6, 10, True, False, L(half.crop((0, 0, 4, 4))))]))
#  One frame, a pixel.
save("one_pixel", animation(1, 1, [anmf(0, 0, 1, 1, 0, True, False, L(red.crop((0, 0, 1, 1))))], loops=1))

# ------------------------------------------------------ Pillow's own encoder
for n in range(6):
    w, h = rng.choice([(30, 20), (48, 48), (64, 40)])
    ims = []
    base = picture(w, h, n % 2 == 0)
    for k in range(rng.randint(2, 7)):
        im = base.copy()
        d = ImageDraw.Draw(im)
        x, y = rng.randrange(w), rng.randrange(h)
        d.rectangle((x, y, x + rng.randrange(1, w), y + rng.randrange(1, h)),
                    fill=(rng.randrange(256), rng.randrange(256), rng.randrange(256), rng.choice([0, 128, 255])))
        ims.append(im)
        base = im if n % 3 else base
    b = io.BytesIO()
    ims[0].save(b, "WEBP", save_all=True, append_images=ims[1:], lossless=n % 2 == 0, quality=75,
                duration=[rng.choice([20, 100, 500]) for _ in ims], loop=n, kmin=1 if n == 4 else 0,
                kmax=2 if n == 4 else 0, allow_mixed=n == 5)
    save(f"pillow_{n}", b.getvalue())

# ------------------------------------------------------------------ refused
F = anmf(0, 0, 8, 8, 10, True, False, L(red))
save("outside_canvas", animation(8, 8, [F, anmf(4, 4, 8, 8, 10, True, False, L(red))]), refused=True)
save("no_frames", animation(8, 8, []), refused=True)
save("frame_cut_short", animation(8, 8, [F])[:-20], refused=True)
lossy_alpha = still_chunks(half, False)
alph = lossy_alpha[:8 + struct.unpack("<I", lossy_alpha[4:8])[0]]
save("alph_before_vp8l", animation(8, 8, [anmf(0, 0, 8, 8, 10, True, False, alph + L(red))]), refused=True)
vp8x = chunk(b"VP8X", bytes([2 | 16, 0, 0, 0]) + le24(7) + le24(7))
body = b"WEBP" + vp8x + F + chunk(b"ANIM", bytes(6))
save("frame_before_anim", b"RIFF" + struct.pack("<I", len(body)) + body, refused=True)
save("frame_without_image", animation(8, 8, [chunk(b"ANMF", bytes(16) + chunk(b"XYZW", bytes(4)))]), refused=True)

with open(os.path.join(out, "expected.txt"), "w") as f:
    f.write("".join(l + "\n" for l in lines))
print(len(lines), "cases,", sum(l.endswith("refused") for l in lines), "refused")
