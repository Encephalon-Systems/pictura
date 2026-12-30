"""Make tests/data/gif_animation: animated GIFs, each with every frame of its
animation as a browser shows it (8-bit RGBA on the logical screen), from
two independent readers that must agree: ImageMagick's -coalesce and
Pillow's frames. Where the canvas is transparent the colour is 0, as
Pictura writes it.

ImageMagick is the reference. Pillow must agree, except in a file where
a frame without a disposal method follows one with a method: Pillow keeps
the earlier method there (it sets the method only when the extension
gives one other than 0), which ImageMagick, browsers and the GIF
specification do not.

Three writers: Pillow (frames it crops to what changed, every disposal
method, transparency, delays, loop counts), ImageMagick (offsets on a
larger screen, local colour tables, interlacing, every disposal) and a
small encoder here (a frame reaching past the screen, Restore on the first
frame, a file without its trailer).

For each case NAME: NAME.gif, NAME.frames (every frame's pixels, one after
another) and NAME.info ("loops N", then one line per frame: "DELAY
DISPOSAL", DISPOSAL 0 to 3). expected.txt lists the cases.

    python3 -I tools/make_gif_animation_cases.py tests/data/gif_animation
        (needs Pillow and magick)
"""
import os, random, struct, subprocess, sys
from PIL import Image

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rng = random.Random(1989)
names = []


def normal(px):
    """Transparent pixels as zeros."""
    px = bytearray(px)
    for i in range(0, len(px), 4):
        if px[i + 3] == 0:
            px[i:i + 4] = b"\0\0\0\0"
    return bytes(px)


def frames_by_magick(path, w, h, n):
    raw = subprocess.run(["magick", path, "-coalesce", "rgba:-"], capture_output=True, check=True).stdout
    size = 4 * w * h
    assert len(raw) == size * n, (path, len(raw), size, n)
    return [normal(raw[k * size:(k + 1) * size]) for k in range(n)]


def frames_by_pillow(path):
    im = Image.open(path)
    out = []
    for k in range(im.n_frames):
        im.seek(k)
        out.append(normal(im.convert("RGBA").tobytes()))
    return out


def gce_list(data):
    """(delay, disposal) of each image, read from the file itself."""
    res, pos = [], 13
    packed = data[10]
    if packed & 0x80:
        pos += 3 * (2 << (packed & 7))
    pending = (0, 0)
    while pos < len(data):
        b = data[pos]
        if b == 0x21:
            label = data[pos + 1]
            if label == 0xF9 and data[pos + 2] == 4:
                pending = (struct.unpack("<H", data[pos + 4:pos + 6])[0], (data[pos + 3] >> 2) & 7)
            pos += 2
            while data[pos]:
                pos += data[pos] + 1
            pos += 1
        elif b == 0x2C:
            p = data[pos + 9]
            pos += 10
            if p & 0x80:
                pos += 3 * (2 << (p & 7))
            pos += 1
            while pos < len(data) and data[pos]:
                pos += data[pos] + 1
            pos += 1
            d, m = pending
            res.append((d, m if m <= 3 else 0))
            pending = (0, 0)
        else:
            break
    return res


def keep(name, check_pillow=True):
    path = f"{out}/{name}.gif"
    data = open(path, "rb").read()
    im = Image.open(path)
    w, h, n = im.width, im.height, im.n_frames
    loops = im.info.get("loop")
    loops = 1 if loops is None else (0 if loops == 0 else loops + 1)
    fm = frames_by_magick(path, w, h, n)
    gces = gce_list(data)
    stale = any(gces[k][1] == 0 and gces[k - 1][1] != 0 for k in range(1, len(gces)))
    if check_pillow and not stale:
        fp = frames_by_pillow(path)
        for k, (a, b) in enumerate(zip(fm, fp)):
            if a != b:
                raise SystemExit(f"{name}: frame {k}: ImageMagick and Pillow disagree")
    assert len(gces) == n, (name, len(gces), n)
    with open(f"{out}/{name}.frames", "wb") as f:
        for fr in fm:
            f.write(fr)
    with open(f"{out}/{name}.info", "w") as f:
        f.write(f"loops {loops}\n")
        for d, m in gces:
            f.write(f"{d} {m}\n")
    names.append(name)


def picture(w, h, base):
    im = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    p = im.load()
    for y in range(h):
        for x in range(w):
            if (x * 7 + y * 3 + base) % 11 < 8:
                p[x, y] = ((x * 37 + base * 50) % 256, (y * 53 + base * 20) % 256, (base * 90 + x + y) % 256, 255)
    return im


# Pillow: it crops each frame to what changed, and writes the disposal,
# delays and loop count given.
for case in range(24):
    w, h = rng.choice([(16, 16), (31, 17), (64, 40), (5, 9), (120, 33)])
    n = rng.randint(2, 6)
    frames = []
    for k in range(n):
        im = picture(w, h, case * 10 + k)
        # a moving block, so frames differ in part only
        bx, by = rng.randrange(w), rng.randrange(h)
        for y in range(by, min(h, by + h // 3 + 1)):
            for x in range(bx, min(w, bx + w // 3 + 1)):
                im.putpixel((x, y), (255, 255, 0, 255) if k % 2 else (0, 0, 0, 0))
        frames.append(im)
    disposal = [rng.randrange(4) for _ in range(n)]
    duration = [rng.choice([0, 20, 50, 100, 70, 1000]) for _ in range(n)]
    kw = dict(save_all=True, append_images=frames[1:], duration=duration, disposal=disposal)
    loop = rng.choice([None, 0, 1, 5])
    if loop is not None:
        kw["loop"] = loop
    name = f"pillow_{case:02d}"
    frames[0].save(f"{out}/{name}.gif", **kw)
    keep(name)

# ImageMagick: frames placed on a larger screen, each with its own colour
# table, interlaced or not, every disposal.
for case in range(12):
    w, h = rng.choice([(40, 30), (64, 64), (23, 41)])
    n = rng.randint(2, 5)
    args = ["magick", "-size", f"{w}x{h}", "xc:none", "-set", "dispose", "None"]
    tmp = []
    for k in range(n):
        fw, fh = rng.randint(1, w), rng.randint(1, h)
        fx, fy = rng.randint(0, w - fw), rng.randint(0, h - fh)
        p = f"{out}/_f{k}.png"
        picture(fw, fh, case * 5 + k).save(p)
        tmp.append(p)
        args += ["-dispose", rng.choice(["None", "Background", "Previous"]), "-delay", str(rng.choice([5, 10, 30])),
                 "(", p, "-repage", f"{w}x{h}+{fx}+{fy}", ")"]
    name = f"magick_{case:02d}"
    if case % 2:
        args += ["-interlace", "GIF"]
    args += ["-loop", str(case % 3), f"{out}/{name}.gif"]
    subprocess.run(args, check=True)
    for p in tmp:
        os.remove(p)
    keep(name)


# A small encoder: uncompressed LZW codes (a Clear before the table grows).
def lzw(indices, bits=8):
    clear, end = 1 << bits, (1 << bits) + 1
    width = bits + 1
    codes = []
    for k, v in enumerate(indices):
        if k % ((1 << width) - clear - 3) == 0:
            codes.append(clear)
        codes.append(v)
    codes.append(end)
    acc = nbits = 0
    raw = bytearray()
    for c in codes:
        acc |= c << nbits
        nbits += width
        while nbits >= 8:
            raw.append(acc & 255)
            acc >>= 8
            nbits -= 8
    if nbits:
        raw.append(acc)
    blocks = bytearray([bits])
    for k in range(0, len(raw), 255):
        chunk = raw[k:k + 255]
        blocks += bytes([len(chunk)]) + chunk
    return bytes(blocks + b"\0")


def gif(w, h, frames, loops=None, trailer=True):
    """frames: (left, top, fw, fh, indices, disposal, delay, transparent index or None)."""
    pal = bytes(sum(([k, 255 - k, (k * 7) % 256] for k in range(256)), []))
    d = b"GIF89a" + struct.pack("<HHBBB", w, h, 0xF7, 0, 0) + pal
    if loops is not None:
        d += b"\x21\xFF\x0bNETSCAPE2.0\x03\x01" + struct.pack("<H", loops) + b"\0"
    for (x, y, fw, fh, idx, disp, delay, tr) in frames:
        # Every frame names a transparent colour (255, unused, when none is
        # given): without one, ImageMagick and Pillow start the screen, and
        # clear it, with the background colour, where browsers and Pictura
        # make it transparent.
        tr = 255 if tr is None else tr
        flags = (disp << 2) | 1
        d += b"\x21\xF9\x04" + bytes([flags]) + struct.pack("<H", delay) + bytes([tr]) + b"\0"
        d += b"\x2C" + struct.pack("<HHHHB", x, y, fw, fh, 0) + lzw(idx)
    if trailer:
        d += b";"
    return d


def handmade(name, data):
    with open(f"{out}/{name}.gif", "wb") as f:
        f.write(data)
    keep(name)


full = lambda w, h, v: [v + (k % 3) for k in range(w * h)]   # never 255
# A frame reaching past the screen: only what lies on it is drawn, and
# cleared.
handmade("past_screen", gif(10, 8, [(0, 0, 10, 8, full(10, 8, 10), 1, 10, None),
                                    (6, 5, 8, 6, full(8, 6, 50), 2, 10, None),
                                    (2, 2, 3, 3, full(3, 3, 90), 0, 10, None)]))
# Restore on the first frame: put back to transparent.
handmade("restore_first", gif(9, 7, [(1, 1, 5, 4, full(5, 4, 20), 3, 5, None),
                                     (4, 3, 5, 4, full(5, 4, 70), 1, 5, None)], loops=0))
# Restore in the middle, under a frame with transparent pixels.
handmade("restore_middle", gif(12, 9, [(0, 0, 12, 9, full(12, 9, 5), 1, 10, None),
                                       (3, 2, 6, 5, [7 if k % 4 else 200 for k in range(30)], 3, 20, 7),
                                       (0, 0, 4, 4, full(4, 4, 120), 2, 30, None),
                                       (8, 5, 4, 4, full(4, 4, 160), 0, 40, None)], loops=2))
# No trailer: the animation ends where the data does.
handmade("no_trailer", gif(6, 6, [(0, 0, 6, 6, full(6, 6, 30), 2, 7, None),
                                  (1, 1, 3, 3, full(3, 3, 60), 0, 7, None)], trailer=False))

with open(f"{out}/expected.txt", "w") as f:
    f.write("\n".join(names) + "\n")
print(len(names), "animations")
