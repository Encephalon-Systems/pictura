"""Make tests/data/apng: animated PNG files (APNG 1.0), each with every
frame of its animation drawn on the canvas, 8-bit RGBA.

The files are written here, chunk by chunk: every colour type and bit depth,
palettes with tRNS, transparent colour keys, Adam7 interlacing, every
filter, the default image as the first frame or apart from the animation,
image data split over several IDAT and fdAT chunks, frames anywhere on the
canvas, each disposal (none, background, previous) and blending (source,
over), delays, loop counts, and chunks to pass over.

Each frame's own pixels come from pypng (an independent, pure-Python
decoder), which reads the frame as a still PNG of its own size (its data
under an IHDR of its size, with the file's PLTE and tRNS), made 8-bit RGBA
by Pictura's rules, as tools/make_png_expected.py makes PngSuite's. The
frames are then put on the canvas as the APNG specification says, and
blended as libwebp and Chromium blend ("over", neither premultiplied, in
their integer arithmetic; over a transparent pixel the frame's own).

Two other players must give the same frames where they can:

- Pillow: for the colour types with alpha (it draws the others in their own
  mode, with no transparent canvas); where no frame blends a partly
  transparent pixel (it pastes through a mask there, which is not "over":
  over a transparent pixel it gives an alpha of a * a / 255); where no frame
  is disposed of as "previous" (it puts back an earlier frame as it was
  shown, not the canvas the frame was drawn on, as the specification and
  Chromium do; Pillow 12 and 13 differ there too); where the default image
  is the first frame (when it is not, Pillow draws the first frame over it,
  not over a transparent canvas); and not interlaced.
- FFmpeg: for the colour types with alpha, at 8 bits, where no frame blends
  a partly transparent pixel and the default image is the first frame.

A default image apart from the animation is checked by neither: there the
frames rest on the specification's rule alone.

For each case NAME: NAME.png, then for one drawn NAME.frames and NAME.info
("loops N", then a line a frame: "LEFT TOP WIDTH HEIGHT NUM DEN DISPOSAL
BLEND"; DISPOSAL 0 none, 1 background, 2 previous, as drawn; BLEND 1 for
over). expected.txt: "NAME ok" or "NAME refused".

    python3 -I tools/make_apng_cases.py tests/data/apng   (needs pypng, Pillow and ffmpeg)
"""
import io, os, random, struct, subprocess, sys, zlib
import png as pypng
from PIL import Image

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rng = random.Random(2004)
lines = []
checked = []   # the cases Pillow's APNG reader gave the same frames for
ff_checked = []   # and FFmpeg's
unplayable = []


def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))


def ihdr(w, h, depth, ctype, interlace):
    return chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, ctype, 0, 0, interlace))


CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
DEPTHS = {0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16]}
ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def pack_row(samples, depth):
    if depth == 16:
        return b"".join(struct.pack(">H", s) for s in samples)
    if depth == 8:
        return bytes(samples)
    out, acc, n = bytearray(), 0, 0
    for s in samples:
        acc = acc << depth | s
        n += depth
        if n == 8:
            out.append(acc)
            acc, n = 0, 0
    if n:
        out.append(acc << (8 - n))
    return bytes(out)


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def filtered(rows, bpp):
    out, prior = b"", bytes(len(rows[0])) if rows else b""
    for row in rows:
        f = rng.randrange(5)
        line = bytearray([f])
        for i, x in enumerate(row):
            a = row[i - bpp] if i >= bpp else 0
            b = prior[i]
            c = prior[i - bpp] if i >= bpp else 0
            pred = [0, a, b, (a + b) // 2, paeth(a, b, c)][f]
            line.append((x - pred) % 256)
        out += bytes(line)
        prior = row
    return out


def image_data(pix, w, h, depth, ctype, interlace):
    """pix: rows of pixels, each a tuple of samples. The zlib stream."""
    ch = CHANNELS[ctype]
    bpp = max(1, depth * ch // 8)
    raw = b""
    passes = ADAM7 if interlace else [(0, 0, 1, 1)]
    for x0, y0, dx, dy in passes:
        cols = range(x0, w, dx)
        rows = [pack_row([s for x in cols for s in pix[y][x]], depth) for y in range(y0, h, dy)]
        if rows and len(cols):
            raw += filtered(rows, bpp)
    return zlib.compress(raw, rng.choice([0, 1, 6, 9]))


def split(data, parts):
    cuts = sorted(rng.sample(range(1, len(data)), min(parts - 1, len(data) - 1))) if len(data) > 1 else []
    edges = [0] + cuts + [len(data)]
    return [data[edges[i]:edges[i + 1]] for i in range(len(edges) - 1)]


def frame_pixels(pix, w, h, depth, ctype, interlace, plte, trns):
    """The frame as Pillow decodes it, alone: RGBA bytes."""
    d = image_data(pix, w, h, depth, ctype, interlace)
    png = b"\x89PNG\r\n\x1a\n" + ihdr(w, h, depth, ctype, interlace) + plte + trns + chunk(b"IDAT", d) + chunk(b"IEND", b"")
    return d, rgba_of(png)


def rgba_of(png):
    """A still PNG as pypng reads it, made 8-bit RGBA by Pictura's rules
    (as tools/make_png_expected.py makes PngSuite's)."""
    w, h, rows, info = pypng.Reader(bytes=png).read()
    rows = [list(r) for r in rows]
    d = info["bitdepth"]
    to8 = (lambda v: v >> 8) if d == 16 else (lambda v: v * 255 // ((1 << d) - 1))
    planes = info["planes"]
    palette, key = info.get("palette"), info.get("transparent")
    if key is not None and not isinstance(key, tuple):
        key = (key,)
    pixels = bytearray()
    for r in rows:
        for x in range(w):
            v = r[x * planes:(x + 1) * planes]
            if palette is not None and planes == 1 and not info["greyscale"]:
                e = palette[v[0]]
                pixels += bytes([e[0], e[1], e[2], e[3] if len(e) == 4 else 255])
            elif planes == 1:
                g = to8(v[0])
                pixels += bytes([g, g, g, 0 if key is not None and tuple(v) == key else 255])
            elif planes == 2:
                pixels += bytes([to8(v[0])] * 3 + [to8(v[1])])
            elif planes == 3:
                pixels += bytes([to8(c) for c in v] + [0 if key is not None and tuple(v) == key else 255])
            else:
                pixels += bytes(to8(c) for c in v)
    return bytes(pixels)


def over(dst, src):
    sa, da = src[3], dst[3]
    if sa == 0:
        return dst
    if sa == 255 or da == 0:
        return src
    dfa = da * (256 - sa) >> 8
    both = sa + dfa
    scale = (1 << 24) // both
    mix = lambda s, d: min(255, (s * sa + d * dfa) * scale >> 24)
    return bytes([mix(src[0], dst[0]), mix(src[1], dst[1]), mix(src[2], dst[2]), min(both, 255)])


def compose(cw, ch, frames):
    """frames: (x, y, w, h, dispose, blend, rgba). Every canvas, and
    whether any pixel was blended partly."""
    canvas = bytearray(4 * cw * ch)
    saved = bytearray(4 * cw * ch)
    out, partial, last = [], False, None
    for k, (x, y, w, h, dispose, blend, rgba) in enumerate(frames):
        if last:
            lx, ly, lw, lh, ld = last
            for yy in range(ly, ly + lh):
                for xx in range(lx, lx + lw):
                    i = 4 * (yy * cw + xx)
                    if ld == 1:
                        canvas[i:i + 4] = bytes(4)
                    elif ld == 2:
                        canvas[i:i + 4] = saved[i:i + 4]
        for yy in range(h):
            for xx in range(w):
                i = 4 * ((y + yy) * cw + x + xx)
                s = rgba[4 * (yy * w + xx):4 * (yy * w + xx) + 4]
                if dispose == 2:
                    saved[i:i + 4] = canvas[i:i + 4]
                if not blend:
                    canvas[i:i + 4] = s
                else:
                    if 0 < s[3] < 255:
                        partial = True
                    canvas[i:i + 4] = over(bytes(canvas[i:i + 4]), s)
        out.append(bytes(canvas))
        last = (x, y, w, h, dispose)
    return out, partial


def zero_clear(b):
    b = bytearray(b)
    for i in range(0, len(b), 4):
        if b[i + 3] == 0:
            b[i:i + 4] = bytes(4)
    return bytes(b)


def random_pixels(w, h, depth, ctype, entries, binary=False):
    top = (1 << depth) - 1
    kind = rng.randrange(3)
    rows = []
    for y in range(h):
        row = []
        for x in range(w):
            if ctype == 3:
                row.append(((x + y) % entries if kind == 0 else rng.randrange(entries),))
                continue
            px = []
            for c in range(CHANNELS[ctype]):
                if ctype in (4, 6) and c == CHANNELS[ctype] - 1:
                    px.append(rng.choice([0, top] if binary else [0, top, rng.randrange(top + 1)]))
                elif kind == 0:
                    px.append((x * 37 + y * 11 + c * 50) * (top + 1) // 256 % (top + 1))
                else:
                    px.append(rng.randrange(top + 1) if kind == 1 else (top if (x // 3 + y // 3) % 2 else 0))
            row.append(tuple(px))
        rows.append(row)
    return rows


def make(name, cw, ch, depth, ctype, interlace, frames, default_is_frame=True, loops=0, extra=b"",
         check_pillow=True, actl_frames=None, binary=False, must_check=False):
    """frames: list of (x, y, w, h, num, den, dispose, blend); the first
    covers the canvas when it is the default image."""
    entries = 1 << min(depth, 8) if ctype == 3 else 0
    entries = rng.randint(max(1, entries // 2), entries) if ctype == 3 else 0
    plte = chunk(b"PLTE", bytes(rng.randrange(256) for _ in range(3 * entries))) if ctype == 3 else b""
    trns = b""
    if ctype == 3 and rng.random() < 0.7:
        trns = chunk(b"tRNS", bytes(rng.choice([0, 255, rng.randrange(256)]) for _ in range(rng.randint(1, entries))))
    elif ctype == 0 and rng.random() < 0.5:
        trns = chunk(b"tRNS", struct.pack(">H", rng.choice([0, (1 << depth) - 1])))
    elif ctype == 2 and rng.random() < 0.5:
        trns = chunk(b"tRNS", struct.pack(">HHH", 0, 0, 0))
    seq = 0
    count = len(frames) if default_is_frame else len(frames) - 1
    body = ihdr(cw, ch, depth, ctype, interlace)
    actl = chunk(b"acTL", struct.pack(">II", count if actl_frames is None else actl_frames, loops))
    body += (actl + plte + trns) if rng.random() < 0.5 else (plte + actl + trns)
    body += extra
    drawn, rows = [], []
    for k, (x, y, w, h, num, den, dispose, blend) in enumerate(frames):
        pix = random_pixels(w, h, depth, ctype, max(entries, 1), binary)
        data, rgba = frame_pixels(pix, w, h, depth, ctype, interlace, plte, trns)
        control = lambda s: chunk(b"fcTL", struct.pack(">IIIIIHHBB", s, w, h, x, y, num, den, dispose, blend))
        if k == 0:
            if default_is_frame:
                body += control(seq)
                seq += 1
            for part in split(data, rng.randint(1, 3)):
                body += chunk(b"IDAT", part)
            if not default_is_frame:
                continue
        else:
            body += control(seq)
            seq += 1
            for part in split(data, rng.randint(1, 3)):
                body += chunk(b"fdAT", struct.pack(">I", seq) + part)
                seq += 1
        if rng.random() < 0.2:
            body += chunk(b"tEXt", b"Comment\0frame %d" % k)
        shown = 1 if (dispose == 2 and not drawn) else dispose
        drawn.append((x, y, w, h, shown, blend, rgba))
        rows.append(f"{x} {y} {w} {h} {num} {den or 100} {shown} {blend}")
    png = b"\x89PNG\r\n\x1a\n" + body + chunk(b"IEND", b"")
    with open(os.path.join(out, name + ".png"), "wb") as f:
        f.write(png)
    canvases, partial = compose(cw, ch, drawn)
    if actl_frames is not None:
        canvases, rows = canvases[:actl_frames], rows[:actl_frames]
    im = Image.open(io.BytesIO(png))
    #  Pillow draws an animation in the image's own mode: only with alpha
    #  can its canvas be transparent.
    #  And Pillow's "previous" is not the specification's (see above).
    pillow_previous = any(f[4] == 2 for f in drawn)
    if check_pillow and not partial and im.mode == "RGBA" and not pillow_previous and default_is_frame:
        assert im.n_frames == len(canvases), name
        try:
            theirs = []
            for k in range(im.n_frames):
                im.seek(k)
                theirs.append(zero_clear(im.convert("RGBA").tobytes()))
        except (TypeError, OSError) as e:
            theirs = None   # Pillow cannot play it
            unplayable.append(f"{name}: {e}")
        if theirs is not None:
            for k, c in enumerate(canvases):
                assert zero_clear(c) == theirs[k], (name, k)
            checked.append(name)
    #  FFmpeg, likewise, where its canvas has alpha and nothing is blended
    #  partly; it reads no 16-bit APNG, and no default image apart from the
    #  animation.
    if check_pillow and not partial and im.mode == "RGBA" and default_is_frame and depth == 8:
        run = subprocess.run(["ffmpeg", "-v", "error", "-f", "apng", "-i", "-", "-fps_mode", "passthrough",
                              "-f", "rawvideo", "-pix_fmt", "rgba", "-"], input=png, capture_output=True)
        theirs = run.stdout
        assert len(theirs) == len(b"".join(canvases)), (name, run.stderr[:200])
        for k, c in enumerate(canvases):
            assert zero_clear(c) == zero_clear(theirs[k * len(c):(k + 1) * len(c)]), (name, "ffmpeg", k)
        ff_checked.append(name)
    assert not must_check or name in checked or name in ff_checked, (name, unplayable[-1:])
    with open(os.path.join(out, name + ".frames"), "wb") as f:
        f.write(b"".join(canvases))
    with open(os.path.join(out, name + ".info"), "w") as f:
        f.write(f"loops {loops}\n" + "".join(r + "\n" for r in rows))
    lines.append(name + " ok")
    return png


def random_frames(cw, ch, n, default_is_frame):
    frames = []
    for k in range(n):
        if k == 0:
            x, y, w, h = 0, 0, cw, ch   # the default image, a frame or not, is the whole image
        else:
            x, y = rng.randrange(cw), rng.randrange(ch)
            w, h = rng.randint(1, cw - x), rng.randint(1, ch - y)
        frames.append((x, y, w, h, rng.choice([0, 1, 10, 65535]), rng.choice([0, 1, 10, 100, 1000]),
                       rng.randrange(3), rng.randrange(2)))
    return frames


# ------------------------------------------------------------- random cases
n = 0
for ctype, depths in DEPTHS.items():
    for depth in depths:
        for _ in range(4):
            cw, ch = rng.choice([(1, 1), (3, 2), (9, 17), (16, 16), (33, 20)])
            interlace = rng.random() < 0.3
            default = rng.random() < 0.7
            make(f"random_{n:03}", cw, ch, depth, ctype, int(interlace),
                 random_frames(cw, ch, rng.randint(1 if default else 2, 6), default), default,
                 loops=rng.choice([0, 1, 5]))
            n += 1

# ------------------------------------------- cases Pillow plays the same
for k in range(24):
    cw, ch = rng.choice([(5, 4), (16, 16), (24, 13), (40, 40)])
    default = True
    frames = random_frames(cw, ch, rng.randint(2, 7), default)
    #  "Previous" only right after a frame left as it is (FFmpeg agrees with
    #  the specification there); interlaced or with "previous", only FFmpeg
    #  can check it, and only at 8 bits.
    frames = [f if f[6] != 2 or (j >= 2 and frames[j - 1][6] == 0) else f[:6] + (0,) + f[7:]
              for j, f in enumerate(frames)]
    ffmpeg_only = k % 4 == 1 or any(f[6] == 2 for f in frames[1:])
    make(f"pillow_{k:02}", cw, ch, 8 if ffmpeg_only else rng.choice([8, 16]), 6, int(k % 4 == 1), frames, default,
         loops=k % 3, binary=True, must_check=True)

# -------------------------------------------------------------- particular
#  Each disposal, one after another, over a canvas-wide first frame.
make("dispose_each", 12, 12, 8, 6, 0, [(0, 0, 12, 12, 1, 10, 0, 0), (2, 2, 6, 6, 1, 10, 2, 1),
                                       (4, 4, 6, 6, 1, 10, 1, 1), (0, 0, 5, 5, 1, 10, 0, 1)])
#  Previous on the first frame is drawn as background.
make("previous_first", 8, 8, 8, 6, 0, [(0, 0, 8, 8, 1, 10, 2, 0), (2, 2, 4, 4, 1, 10, 0, 1)])
#  The default image apart from the animation.
make("default_apart", 10, 10, 8, 2, 0, [(0, 0, 10, 10, 0, 0, 0, 0), (1, 1, 5, 5, 1, 2, 0, 0),
                                        (3, 3, 7, 7, 1, 2, 1, 0)], default_is_frame=False)
#  acTL says fewer frames than there are: only those are drawn.
png = make("fewer_frames", 6, 6, 8, 6, 0, [(0, 0, 6, 6, 1, 10, 0, 0), (1, 1, 2, 2, 1, 10, 0, 0)],
           actl_frames=1, check_pillow=False)
#  A chunk Pictura passes over, before the frames.
make("other_chunks", 6, 6, 8, 6, 0, [(0, 0, 6, 6, 1, 10, 0, 0), (1, 1, 4, 4, 1, 10, 0, 1)],
     extra=chunk(b"tEXt", b"Title\0x") + chunk(b"gAMA", struct.pack(">I", 45455)))

# A file whose acTL is not read (no frames): a still image, one frame.
with open(os.path.join(out, "random_000.png"), "rb") as f:
    still = f.read()


def chunks_of(png):
    p, out = 8, []
    while p < len(png):
        n = struct.unpack(">I", png[p:p + 4])[0]
        out.append(png[p:p + 12 + n])
        p += 12 + n
    return out


# ------------------------------------------------------------------ refused
def refused(name, png):
    with open(os.path.join(out, name + ".png"), "wb") as f:
        f.write(png)
    lines.append(name + " refused")


base = make("base", 8, 8, 8, 6, 0, [(0, 0, 8, 8, 1, 10, 0, 0), (2, 2, 4, 4, 1, 10, 1, 1),
                                    (0, 0, 3, 3, 1, 10, 0, 0)])
parts = chunks_of(base)
types = [c[4:8] for c in parts]


def rebuild(cs):
    return b"\x89PNG\r\n\x1a\n" + b"".join(cs)


def recrc(c):
    return chunk(c[4:8], c[8:-4])


k = types.index(b"fcTL", types.index(b"IDAT"))
fc = bytearray(parts[k][8:-4])
bad = fc[:]; bad[0:4] = struct.pack(">I", 7)
refused("sequence_wrong", rebuild(parts[:k] + [chunk(b"fcTL", bytes(bad))] + parts[k + 1:]))
bad = fc[:]; bad[12:16] = struct.pack(">I", 6)
refused("outside_canvas", rebuild(parts[:k] + [chunk(b"fcTL", bytes(bad))] + parts[k + 1:]))
bad = fc[:]; bad[24] = 3
refused("dispose_unknown", rebuild(parts[:k] + [chunk(b"fcTL", bytes(bad))] + parts[k + 1:]))
f = types.index(b"fdAT")
c = bytearray(parts[f]); c[-1] ^= 1
refused("fdat_crc", rebuild(parts[:f] + [bytes(c)] + parts[f + 1:]))
d = parts[f][8:-4]
refused("fdat_short", rebuild(parts[:f] + [chunk(b"fdAT", d[:4] + d[4:len(d) // 2])] + parts[f + 1:]))
i = types.index(b"IDAT")
refused("fdat_before_idat", rebuild(parts[:i] + [parts[f]] + parts[i:]))
first = types.index(b"fcTL")
fc0 = bytearray(parts[first][8:-4]); fc0[4:8] = struct.pack(">I", 4)
refused("default_not_whole", rebuild(parts[:first] + [chunk(b"fcTL", bytes(fc0))] + parts[first + 1:]))
refused("frame_without_data", rebuild(parts[:f] + parts[types.index(b"IEND"):]))
refused("cut_short", base[:len(base) - 40])

with open(os.path.join(out, "expected.txt"), "w") as fh:
    fh.write("".join(l + "\n" for l in lines))
print(len(lines), "cases,", sum(l.endswith("refused") for l in lines), "refused,", len(checked),
      "also as Pillow plays them,", len(ff_checked), "as FFmpeg does")
for u in unplayable:
    print("Pillow could not play", u)
