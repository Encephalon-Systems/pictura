"""Make tests/data/gif: GIF files, each with the 8-bit RGBA pixels of its
first image as Pictura draws it, read by Pillow (an independent decoder):

- the logical screen, transparent outside the first image's rectangle;
- a pixel of the transparent colour is (0, 0, 0, 0) (Pillow keeps the
  palette's red, green and blue under alpha 0; Pictura writes zeros).

Three writers, so that no one encoder's habits are all that is tested:
Pillow (sizes, palette sizes, interlacing, transparency), ImageMagick
(offsets on a larger screen, local colour tables, an animation) and a small
LZW encoder here (a table that fills with no Clear, which Pillow and
browsers read on; a screen of 0 by 0; the files that must be refused).

expected.txt: "NAME ok" (NAME.rgba holds the pixels) or "NAME refused".

    python3 -I tools/make_gif_cases.py tests/data/gif   (needs Pillow and magick)
"""
import os, random, struct, subprocess, sys
from PIL import Image

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
lines = []
rng = random.Random(1990)


def expected(path):
    """The first image as Pictura draws it, from Pillow."""
    im = Image.open(path)
    im.seek(0)
    x0, y0, x1, y1 = im.tile[0][1] if im.tile else (0, 0, im.width, im.height)
    rgba = im.convert("RGBA")
    w, h = rgba.size
    px = bytearray(rgba.tobytes())
    for y in range(h):
        for x in range(w):
            i = 4 * (y * w + x)
            if not (x0 <= x < x1 and y0 <= y < y1) or px[i + 3] == 0:
                px[i:i + 4] = b"\0\0\0\0"
    return bytes(px)


def keep(name, path=None):
    path = path or f"{out}/{name}.gif"
    with open(f"{out}/{name}.rgba", "wb") as f:
        f.write(expected(path))
    lines.append(f"{name} ok")


def refuse(name, data):
    with open(f"{out}/{name}.gif", "wb") as f:
        f.write(data)
    lines.append(f"{name} refused")


def picture(w, h, colours, smooth):
    """A picture with structure (gradients, blocks) and noise."""
    im = Image.new("RGB", (w, h))
    p = im.load()
    for y in range(h):
        for x in range(w):
            if smooth:
                p[x, y] = (x * 255 // max(1, w - 1), y * 255 // max(1, h - 1), (x * y) % 256)
            else:
                p[x, y] = (rng.randrange(256), rng.randrange(256), rng.randrange(256))
    return im.quantize(colors=colours, dither=Image.Dither.NONE)


# --- Pillow's writer -------------------------------------------------------
for w, h in [(1, 1), (3, 5), (17, 13), (100, 60), (257, 3), (8, 1), (1, 9), (31, 31)]:
    for colours in [2, 4, 16, 256]:
        for interlace in [False, True]:
            name = f"pil_{w}x{h}_c{colours}{'_i' if interlace else ''}"
            picture(w, h, colours, smooth=(w * h > 50)).save(f"{out}/{name}.gif", interlace=interlace,
                                                           optimize=False)
            keep(name)
# Noise large enough that the table fills and Clear codes are needed.
picture(300, 300, 256, smooth=False).save(f"{out}/pil_noise_300.gif", optimize=False)
keep("pil_noise_300")
# Transparency.
for w, h, colours in [(20, 10, 16), (64, 64, 256), (5, 5, 2)]:
    im = picture(w, h, colours, smooth=True)
    name = f"pil_transparent_{w}x{h}_c{colours}"
    im.save(f"{out}/{name}.gif", transparency=1, optimize=False)
    keep(name)

# --- ImageMagick's writer --------------------------------------------------
def magick(name, *args):
    subprocess.run(["magick", *args, f"{out}/{name}.gif"], check=True)
    keep(name)


magick("im_gradient", "-size", "120x80", "gradient:red-blue", "-colors", "64")
magick("im_interlaced", "-size", "97x61", "plasma:fractal", "-seed", "7", "-colors", "200", "-interlace", "GIF")
magick("im_offset", "-size", "20x10", "xc:orange", "-page", "40x30+10+5", "-colors", "8")
magick("im_offset_clipped", "-size", "30x30", "xc:teal", "-page", "40x30+25+20", "-colors", "8")
magick("im_animation", "-delay", "10", "-size", "32x24", "xc:red", "xc:lime", "xc:blue", "-loop", "0")
magick("im_local_tables", "-size", "40x20", "gradient:yellow-purple", "-size", "40x20", "gradient:cyan-black",
       "+remap", "-colors", "32")
magick("im_grey", "-size", "50x50", "gradient:", "-colorspace", "Gray", "-colors", "16")
magick("im_mono", "-size", "33x17", "pattern:checkerboard", "-monochrome")
magick("im_transparent", "-size", "40x40", "xc:none", "-fill", "red", "-draw", "circle 20,20 20,5")

# --- Hand-made -------------------------------------------------------------
def lzw(indices, min_size, clear_at_start=True, clear_when_full=True):
    """GIF's LZW: codes low bit first, wider when the table needs it."""
    clear, end = 1 << min_size, (1 << min_size) + 1
    bits = []

    def put(c, width):
        bits.extend((c >> k) & 1 for k in range(width))

    table = {(i,): i for i in range(clear)}
    nxt, width = end + 1, min_size + 1
    if clear_at_start:
        put(clear, width)
    run = ()
    for v in indices:
        if run + (v,) in table:
            run = run + (v,)
            continue
        put(table[run], width)
        if nxt < 4096:
            table[run + (v,)] = nxt
            nxt += 1
            if nxt > (1 << width) and width < 12:
                width += 1
        elif clear_when_full:
            put(clear, width)
            table = {(i,): i for i in range(clear)}
            nxt, width = end + 1, min_size + 1
        run = (v,)
    if run:
        put(table[run], width)
    put(end, width)
    data = bytearray()
    for k in range(0, len(bits), 8):
        data.append(sum(b << j for j, b in enumerate(bits[k:k + 8])))
    return bytes(data)


def gif(w, h, palette, indices, min_size, screen=None, at=(0, 0), interlace=False, **kw):
    sw, sh = screen or (w, h)
    n = len(palette)
    size_bits = max(1, (n - 1).bit_length()) - 1
    table = b"".join(bytes(c) for c in palette) + b"\0" * (3 * ((2 << size_bits) - n))
    out_ = b"GIF89a" + struct.pack("<HHBBB", sw, sh, 0x80 | size_bits, 0, 0) + table
    out_ += b"\x2c" + struct.pack("<HHHHB", at[0], at[1], w, h, 0x40 if interlace else 0)
    data = lzw(indices, min_size, **kw)
    out_ += bytes([min_size])
    for k in range(0, len(data), 255):
        chunk = data[k:k + 255]
        out_ += bytes([len(chunk)]) + chunk
    return out_ + b"\0\x3b"


grey = [(i, i, i) for i in range(256)]
noise = [rng.randrange(256) for _ in range(200 * 200)]
hand = [
    ("hand_full_table_no_clear", gif(200, 200, grey, noise, 8, clear_when_full=False)),
    ("hand_no_clear_at_start", gif(16, 16, grey[:16], [rng.randrange(16) for _ in range(256)], 4,
                                    clear_at_start=False)),
    ("hand_two_colours_size_2", gif(9, 7, [(255, 0, 0), (0, 0, 255)], [rng.randrange(2) for _ in range(63)], 2)),
    ("hand_past_the_table", gif(4, 4, [(10, 20, 30), (40, 50, 60)], [0, 1, 2, 3] * 4, 2)),
    ("hand_full_table_with_clears", gif(200, 200, grey, noise, 8)),
]
for name, data in hand:
    with open(f"{out}/{name}.gif", "wb") as f:
        f.write(data)
    keep(name)

# The encoder above is this script's own: Pillow must read back exactly
# the indices each file was written from, or the file is wrong.
def indices_of(path):
    im = Image.open(path)
    im.seek(0)
    return list(im.tobytes()) if im.mode in ("P", "L") else None


assert indices_of(f"{out}/hand_full_table_no_clear.gif") == noise, "no-clear file misencoded"
assert indices_of(f"{out}/hand_full_table_with_clears.gif") == noise, "clears file misencoded"
assert indices_of(f"{out}/hand_past_the_table.gif") == [0, 1, 2, 3] * 4, "past-table file misencoded"

# A screen of 0 by 0: as large as the image (Pillow reads it so too).
zero = bytearray(gif(6, 4, grey[:4], [k % 4 for k in range(24)], 2))
zero[6:10] = b"\0\0\0\0"
with open(f"{out}/hand_zero_screen.gif", "wb") as f:
    f.write(zero)
keep("hand_zero_screen")

good = gif(16, 16, grey[:16], [rng.randrange(16) for _ in range(256)], 4)
refuse("bad_signature", b"GIF88a" + good[6:])
refuse("bad_not_gif", b"\x89PNG\r\n\x1a\n" + b"\0" * 40)
refuse("bad_header_only", good[:13])
refuse("bad_no_image", good[:13 + 48] + b"\x3b")
refuse("bad_code_size_12", good[:13 + 48 + 10] + b"\x0c" + good[13 + 48 + 11:])
refuse("bad_truncated_data", good[:len(good) - 40])
refuse("bad_code_past_table", gif(4, 4, grey[:4], [0], 2)[:13 + 12 + 10 + 1] + b"\x02\x7c\x0f\0\x3b")

with open(f"{out}/expected.txt", "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "cases;", sum(1 for l in lines if l.endswith("refused")), "to refuse")
