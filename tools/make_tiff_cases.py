"""Make tests/data/tiff: TIFF files of known pixels, and cases.txt.

Each source picture is made here, so its pixels are known exactly; it is
written uncompressed by tifffile and then rewritten by libtiff's tiffcp in
other compressions, layouts and byte orders. A case is right when Pictura
gives the known pixels back, by these rules:

- RGBA out, 8 or 16 bits a sample. From 16 bits to 8, the high byte; from
  8 to 16, times 257; 1, 2 and 4-bit samples scaled exactly (times 255,
  85 or 17; or 65535, 21845 or 4369).
- A 32 or 64-bit integer sample is cut to its high 16 bits; a signed one is
  moved up by half its range first. A floating-point one becomes the 16-bit
  floor (v * 65535 + 1/2) of v held to 0 .. 1, exactly (Fractions), NaN 0.
  Each is then a 16-bit sample.
- CMYK, at the output depth (each sample converted first), as libtiff's
  RGBA reader: R = (max - K) * (max - C) // max, and so for G and B.
- WhiteIsZero is inverted. A palette's 16-bit entries give 16 bits, or
  their high byte.
- Associated (premultiplied) alpha is undone last, at the output depth
  (each sample is converted first): (c * max + a / 2) / a, at most max,
  and 0 where a is 0.

cases.txt: name, status, then for "ok" the width, height, page and the
CRC-32 of four outputs: the whole image at 8 and 16 bits, and the region
(RX, RY, RW, RH) at 8 and 16.

    python3 -I tools/make_tiff_cases.py tests/data/tiff   (needs numpy, tifffile, tiffcp)
"""
import os, subprocess, sys, zlib
import numpy as np
import tifffile

out = sys.argv[1]
tmp = out + "/.src"
os.makedirs(tmp, exist_ok=True)
W, H = 67, 45
REGION = (5, 3, 40, 30)
rng = np.random.default_rng(1986)
yy, xx = np.mgrid[0:H, 0:W]

def gradient(maxval, salt=0):
    base = (xx * 7 + yy * 13 + salt * 31) % (maxval + 1)
    noise = rng.integers(0, maxval + 1, size=(H, W))
    return np.where((xx + yy) % 5 == 0, noise, base).astype(np.int64)

def scale(v, bits, to):
    if bits == to:
        return v
    if bits == 16 and to == 8:
        return v >> 8
    if bits == 8 and to == 16:
        return v * 257
    return v * ((1 << to) - 1) // ((1 << bits) - 1)

def unpremultiply(c, a, maxval):
    return np.where(a == 0, 0, np.minimum(maxval, (c * maxval + a // 2) // np.maximum(a, 1)))

sources = {}   # name -> (path, rgba at 8, rgba at 16)
kinds = {}     # name -> "low" (1, 2 or 4 bits), "int", "wide" (32 or 64-bit integers), "float"

def add(name, write, rgba_of, kind=None):
    path = f"{tmp}/{name}.tif"
    write(path)
    sources[name] = (path, rgba_of(8), rgba_of(16))
    kinds[name] = kind or ("low" if name.endswith(("1", "2", "4")) and not name.endswith("16") else "int")

def grey(bits, white_is_zero=False):
    v = gradient((1 << bits) - 1)
    def write(path):
        data = (1 << bits) - 1 - v if white_is_zero else v
        dtype = np.uint16 if bits == 16 else np.uint8
        tifffile.imwrite(path, data.astype(dtype), photometric="miniswhite" if white_is_zero else "minisblack",
                         bitspersample=bits if bits < 8 else None)
    def rgba(to):
        g = scale(v, bits, to)
        return np.stack([g, g, g, np.full_like(g, (1 << to) - 1)], -1)
    return write, rgba

for bits in (1, 2, 4, 8, 16):
    add(f"grey{bits}", *grey(bits))
add("white-is-zero8", *grey(8, True))
add("white-is-zero1", *grey(1, True))

def write_palette(path, idx, cmap, bits):
    """A little-endian, uncompressed, one-strip palette TIFF, written by
    hand: tifffile gives a 4-bit image a 256-entry colour map, which TIFF
    does not allow (it has 2**bits)."""
    import struct
    rows = []
    for r in idx:
        bitsrow = "".join(format(int(v), f"0{bits}b") for v in r)
        bitsrow += "0" * (-len(bitsrow) % 8)
        rows.append(int(bitsrow, 2).to_bytes(len(bitsrow) // 8, "big"))
    pixels = b"".join(rows)
    cm = b"".join(struct.pack("<H", int(v)) for v in cmap.reshape(-1))
    entries = [(256, 3, 1, W), (257, 3, 1, H), (258, 3, 1, bits), (259, 3, 1, 1), (262, 3, 1, 3),
               (273, 4, 1, None), (277, 3, 1, 1), (278, 3, 1, H), (279, 4, 1, len(pixels)),
               (320, 3, len(cmap.reshape(-1)), None)]
    ifd_at = 8
    data_at = ifd_at + 2 + 12 * len(entries) + 4
    cm_at, px_at = data_at, data_at + len(cm)
    ifd = struct.pack("<H", len(entries))
    for tag, typ, count, value in entries:
        if tag == 273:
            value = px_at
        if tag == 320:
            ifd += struct.pack("<HHII", tag, typ, count, cm_at)
        elif typ == 3:
            ifd += struct.pack("<HHIHH", tag, typ, count, value, 0)
        else:
            ifd += struct.pack("<HHII", tag, typ, count, value)
    ifd += struct.pack("<I", 0)
    with open(path, "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", ifd_at) + ifd + cm + pixels)

def palette(bits):
    n = 1 << bits
    cmap = rng.integers(0, 65536, size=(3, n)).astype(np.uint16)
    idx = gradient(n - 1)
    def write(path):
        if bits < 8:
            write_palette(path, idx, cmap, bits)
        else:
            tifffile.imwrite(path, idx.astype(np.uint8), photometric="palette", colormap=cmap)
    def rgba(to):
        c = cmap.astype(np.int64)[:, idx]
        c = c if to == 16 else c >> 8
        return np.stack([c[0], c[1], c[2], np.full_like(idx, (1 << to) - 1)], -1)
    return write, rgba

for bits in (4, 8):
    add(f"palette{bits}", *palette(bits))

def colour(bits, alpha=None, grey_alpha=False, planar="contig"):
    maxval = (1 << bits) - 1
    chans = [gradient(maxval, s) for s in range(1 if grey_alpha else 3)]
    a = gradient(maxval, 7)
    if alpha == "associated":
        chans = [c * a // maxval for c in chans]   # stored premultiplied
    def write(path):
        planes = chans + ([a] if alpha else [])
        data = np.stack(planes, -1).astype(np.uint16 if bits == 16 else np.uint8)
        extra = {"extrasamples": [1 if alpha == "associated" else 2]} if alpha else {}
        if planar == "separate":
            data = np.moveaxis(data, -1, 0)
        tifffile.imwrite(path, data, photometric="minisblack" if grey_alpha else "rgb", planarconfig=planar,
                         **extra)
    def rgba(to):
        cs = [scale(c, bits, to) for c in chans]
        al = scale(a if alpha else np.full_like(a, maxval), bits, to)
        if alpha == "associated":
            cs = [unpremultiply(c, al, (1 << to) - 1) for c in cs]
        if grey_alpha:
            cs = cs * 3
        return np.stack(cs + [al], -1)
    return write, rgba

add("rgb8", *colour(8))
add("rgb16", *colour(16))
add("rgba8", *colour(8, "unassociated"))
add("rgba16", *colour(16, "unassociated"))
add("rgba8-premultiplied", *colour(8, "associated"))
add("grey-alpha8", *colour(8, "unassociated", grey_alpha=True))
# tiffcp cannot make 16-bit planar files from contiguous ones: written planar here.
add("rgb16-planar", *colour(16, planar="separate"))
add("rgba16-planar", *colour(16, "unassociated", planar="separate"))

# Samples tiff2rgba never reads: CMYK, signed, wide and floating-point.
from fractions import Fraction

def out_of_16(v16, to):
    return v16 if to == 16 else v16 >> 8

def cmyk(bits, alpha=False):
    maxval = (1 << bits) - 1
    inks = [gradient(maxval, s + 3) for s in range(4)]
    a = gradient(maxval, 9)
    def write(path):
        data = np.stack(inks + ([a] if alpha else []), -1).astype(np.uint16 if bits == 16 else np.uint8)
        tifffile.imwrite(path, data, photometric="separated", **({"extrasamples": [2]} if alpha else {}))
    def rgba(to):
        m = (1 << to) - 1
        c, mg, y, k = [scale(v, bits, to) for v in inks]
        rgb = [(m - k) * (m - v) // m for v in (c, mg, y)]
        return np.stack(rgb + [scale(a, bits, to) if alpha else np.full_like(c, m)], -1)
    return write, rgba

for bits in (8, 16):
    add(f"cmyk{bits}", *cmyk(bits))
add("cmyka8", *cmyk(8, True))

def wide_int(bits, signed, channels=1):
    """Grey or RGB integers of BITS bits, signed or not: as 16-bit samples."""
    lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
    vals = []
    for s in range(channels):
        v = rng.integers(lo, hi, size=(H, W), endpoint=True, dtype=np.int64 if bits < 64 or signed else np.uint64)
        v[0, :4] = [lo, hi, 0, lo + 1]   # the ends
        vals.append(v)
    def as16(v):
        u = [int(x) - lo for x in v.reshape(-1)]   # moved up by half the range, if signed
        u = [x >> (bits - 16) if bits > 16 else x for x in u]
        b = min(bits, 16)
        return np.array([x if b == 16 else x << (16 - b) for x in u], dtype=np.int64).reshape(H, W), b
    def write(path):
        dt = {(8, True): np.int8, (16, True): np.int16, (32, True): np.int32, (64, True): np.int64,
              (8, False): np.uint8, (16, False): np.uint16, (32, False): np.uint32, (64, False): np.uint64}[(bits, signed)]
        data = np.stack(vals, -1) if channels > 1 else vals[0]
        tifffile.imwrite(path, data.astype(dt), photometric="rgb" if channels == 3 else "minisblack")
    def rgba(to):
        cs = []
        for v in vals:
            u16, b = as16(v)
            u = u16 >> (16 - b) if b < 16 else u16   # back to its own depth, for scale()
            cs.append(scale(u, b, to))
        cs = cs * 3 if channels == 1 else cs
        return np.stack(cs + [np.full_like(cs[0], (1 << to) - 1)], -1)
    return write, rgba

add("signed8", *wide_int(8, True), kind="int")
add("signed16", *wide_int(16, True), kind="int")
add("signed32", *wide_int(32, True), kind="wide")
add("unsigned32", *wide_int(32, False), kind="wide")
add("unsigned64", *wide_int(64, False), kind="wide")
add("signed-rgb16", *wide_int(16, True, 3), kind="int")

def float16_of(x):
    """floor (x * 65535 + 1/2) of x held to 0 .. 1, exactly; NaN 0."""
    if x != x:
        return 0
    if x <= 0:
        return 0
    if x >= 1:
        return 65535
    return int(Fraction(x) * 65535 + Fraction(1, 2))

SPECIAL = [float("nan"), float("inf"), float("-inf"), -0.0, -0.25, 1.0, 1.5, 0.5, 1e-30, 2.0 ** -17, 2.0 ** -16,
           0.999999, 7.6e-6, 1e-5]

def floats(dtype, channels=1):
    vals = []
    for s in range(channels):
        v = rng.random((H, W)) * 1.2 - 0.1
        v = v.astype(dtype)
        flat = v.reshape(-1)
        flat[:len(SPECIAL)] = np.array(SPECIAL).astype(dtype)
        if dtype == np.float16:
            flat[len(SPECIAL):len(SPECIAL) + 3] = np.array([6e-8, 3e-5, 0.000977], dtype=np.float16)   # subnormals
        vals.append(v)
    def write(path):
        data = np.stack(vals, -1) if channels > 1 else vals[0]
        tifffile.imwrite(path, data, photometric="rgb" if channels == 3 else "minisblack")
    def rgba(to):
        cs = [out_of_16(np.vectorize(lambda x: float16_of(float(x)))(v).astype(np.int64), to) for v in vals]
        cs = cs * 3 if channels == 1 else cs
        return np.stack(cs + [np.full_like(cs[0], (1 << to) - 1)], -1)
    return write, rgba

add("float16", *floats(np.float16), kind="float")
add("float32", *floats(np.float32), kind="float")
add("float64", *floats(np.float64), kind="float")
add("float-rgb32", *floats(np.float32, 3), kind="float")

# Adobe's 24-bit floats (1, 7 and 16 bits; bias 63): written by hand, as no
# tool here writes them; uncompressed, and Deflate with the floating-point predictor.
def f24_value(raw):
    sign, e, m = raw >> 23, (raw >> 16) & 127, raw & 0xFFFF
    if e == 127:
        return float("nan") if m else (float("-inf") if sign else float("inf"))
    v = Fraction(m, 1 << 16) * Fraction(2) ** (1 - 63) if e == 0 else (1 + Fraction(m, 1 << 16)) * Fraction(2) ** (e - 63)
    return -v if sign else v

f24 = rng.integers(0, 1 << 24, size=(H, W)).astype(np.int64)
f24[(f24 >> 16 & 127) < 40] &= ~(1 << 23)   # most of them small and positive: a picture, not noise
f24 = np.where((xx + yy) % 3 == 0, (62 << 16) | (f24 & 0xFFFF), f24)   # half to 1
f24.reshape(-1)[:6] = [127 << 16, (127 << 16) | 1, (1 << 23) | (127 << 16), 63 << 16, 0, 1]

def write_float24(path, predictor):
    import struct
    rows = []
    for r in range(H):
        samples = [int(v) for v in f24[r]]
        if predictor:
            planes = bytearray(3 * W)
            for c, v in enumerate(samples):
                for j in range(3):   # j = 0: the high byte
                    planes[j * W + c] = (v >> (8 * (2 - j))) & 255
            for i in range(len(planes) - 1, 0, -1):
                planes[i] = (planes[i] - planes[i - 1]) & 255
            rows.append(bytes(planes))
        else:
            rows.append(b"".join(v.to_bytes(3, "little") for v in samples))
    pixels = zlib.compress(b"".join(rows)) if predictor else b"".join(rows)
    entries = [(256, 3, 1, W), (257, 3, 1, H), (258, 3, 1, 24), (259, 3, 1, 8 if predictor else 1), (262, 3, 1, 1),
               (273, 4, 1, 0), (277, 3, 1, 1), (278, 3, 1, H), (279, 4, 1, len(pixels)), (317, 3, 1, 3 if predictor else 1),
               (339, 3, 1, 3)]
    ifd = struct.pack("<H", len(entries))
    px_at = 8 + 2 + 12 * len(entries) + 4
    for tag, typ, count, value in entries:
        value = px_at if tag == 273 else value
        ifd += struct.pack("<HHIHH", tag, typ, count, value, 0) if typ == 3 else struct.pack("<HHII", tag, typ, count, value)
    with open(path, "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", 8) + ifd + struct.pack("<I", 0) + pixels)

def float16_of_any(x):
    return float16_of(x) if isinstance(x, float) else (0 if x <= 0 else 65535 if x >= 1 else int(x * 65535 + Fraction(1, 2)))

def f24_rgba(to):
    g = out_of_16(np.vectorize(lambda r: float16_of_any(f24_value(int(r))))(f24).astype(np.int64), to)
    return np.stack([g, g, g, np.full_like(g, (1 << to) - 1)], -1)

def crc(a, to):
    dtype = ">u2" if to == 16 else "u1"   # 16-bit samples big-endian, as Pictura gives them as bytes
    return zlib.crc32(np.ascontiguousarray(a).astype(dtype).tobytes())

lines = []

def add_line(name, sname, page=0):
    _, r8, r16 = sources[sname]
    x, y, w, h = REGION
    lines.append(" ".join([name, "ok", str(r8.shape[1]), str(r8.shape[0]), str(page)]
                          + [f"{crc(r8, 8):08x}", f"{crc(r16, 16):08x}",
                             f"{crc(r8[y:y + h, x:x + w], 8):08x}", f"{crc(r16[y:y + h, x:x + w], 16):08x}"]))

def case(name, src, args, status="ok", page=0, extra_pages=None):
    path = f"{out}/{name}.tif"
    cmd = ["tiffcp", *args, src] + (extra_pages or []) + [path]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print("tiffcp refused", name, r.stderr.strip()[:120])
        if os.path.exists(path):
            os.remove(path)
        return
    if status != "ok":
        lines.append(f"{name} {status}")
        return
    _, r8, r16 = sources[os.path.basename(src)[:-4]] if page == 0 else sources[extra_pages_names[page]]
    x, y, w, h = REGION
    lines.append(" ".join([name, "ok", str(r8.shape[1]), str(r8.shape[0]), str(page)]
                          + [f"{crc(r8, 8):08x}", f"{crc(r16, 16):08x}",
                             f"{crc(r8[y:y + h, x:x + w], 8):08x}", f"{crc(r16[y:y + h, x:x + w], 16):08x}"]))

layouts = {"strips": ["-s", "-r", "7"], "tiles": ["-t", "-w", "16", "-l", "16"]}
for sname, (src, _, _) in sources.items():
    low = kinds[sname] == "low"
    methods = (["none", "lzw", "zip", "packbits"] + ([] if low else ["lzw:2", "zip:2"])
               + (["lzw:3", "zip:3"] if kinds[sname] == "float" else []))
    planar16 = sname.endswith("-planar")
    for m in methods:
        for lname, largs in layouts.items():
            if planar16 and lname == "tiles":
                continue   # tiffcp 4.7.2 writes wrong tiles for 16-bit planar images: tifffile's below
            case(f"{sname}-{m.replace(':', '-p')}-{lname}", src, ["-c", m, *largs])
    case(f"{sname}-big-endian", src, ["-B", "-c", "lzw"])
    if planar16:
        data = tifffile.imread(src)
        extra = {"extrasamples": [2]} if data.shape[0] == 4 else {}
        for m in methods:
            comp, pred = {"none": (None, None), "lzw": ("lzw", None), "zip": ("zlib", None),
                          "packbits": ("packbits", None), "lzw:2": ("lzw", 2), "zip:2": ("zlib", 2)}[m]
            name = f"{sname}-{m.replace(':', '-p')}-tiles"
            tifffile.imwrite(f"{out}/{name}.tif", data, photometric="rgb", planarconfig="separate",
                             tile=(16, 16), compression=comp, predictor=pred, **extra)
            add_line(name, sname)
        tifffile.imwrite(f"{out}/{sname}-bigtiff.tif", data, photometric="rgb", planarconfig="separate",
                         tile=(16, 16), compression="zlib", bigtiff=True, byteorder=">", **extra)
        add_line(f"{sname}-bigtiff", sname)
    else:
        case(f"{sname}-bigtiff", src, ["-8", "-c", "zip", *layouts["tiles"]])
    if not low and "palette" not in sname and not sname.startswith(("grey", "white")) and "16" not in sname:
        case(f"{sname}-separate", src, ["-p", "separate", "-c", "lzw"])
        case(f"{sname}-separate-tiles", src, ["-p", "separate", "-c", "zip", *layouts["tiles"]])
    if low:
        case(f"{sname}-lsb2msb", src, ["-f", "lsb2msb", "-c", "none"])

# The 24-bit floats.
for name, predictor in (("float24", False), ("float24-zip-p3", True)):
    write_float24(f"{out}/{name}.tif", predictor)
    sources["float24"] = (None, f24_rgba(8), f24_rgba(16))
    add_line(name, "float24")
# Big-endian 24-bit floats, through tiffcp, which turns their bytes round.
r = subprocess.run(["tiffcp", "-B", "-c", "zip:3", f"{out}/float24.tif", f"{out}/float24-big-endian.tif"],
                   capture_output=True, text=True)
if r.returncode == 0:
    add_line("float24-big-endian", "float24")
else:
    print("tiffcp refused float24-big-endian", r.stderr.strip()[:120])

# YCbCr and L*a*b*, against libtiff's own RGBA reader (tiff2rgba): it is
# the reference for these, as no other reader agrees with it to the byte.
import struct

def write_tiff(path, tags, blocks, width, height, block_w=None, block_h=None, big_endian=False):
    """A one-page TIFF written by hand: TAGS a list of (tag, type, values),
    BLOCKS the strips or tiles (tiles when BLOCK_W is given) as bytes."""
    e = ">" if big_endian else "<"
    size = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1}
    fmt = {1: "B", 3: "H", 4: "I"}
    tiled = block_w is not None
    tags = list(tags) + [(322, 3, [block_w]), (323, 3, [block_h])] if tiled else list(tags)
    tags += [(324 if tiled else 273, 4, [0] * len(blocks)), (325 if tiled else 279, 4, [len(b) for b in blocks])]
    if not tiled:
        tags.append((278, 3, [block_h or height]))
    tags.sort()
    head = 8
    ifd_size = 2 + 12 * len(tags) + 4
    extra_at = head + ifd_size
    extra = b""
    blocks_at = []
    data_at = extra_at + sum(len(v) * size[t] for _, t, v in tags if len(v) * size[t] > 4) + 16
    pos = data_at
    for b_ in blocks:
        blocks_at.append(pos)
        pos += len(b_)
    ifd = struct.pack(e + "H", len(tags))
    for tag, typ, vals in tags:
        if tag in (273, 324):
            vals = blocks_at
        if typ == 5:
            raw = b"".join(struct.pack(e + "II", n, d) for n, d in vals)
        else:
            raw = b"".join(struct.pack(e + fmt[typ], v) for v in vals)
        if len(raw) <= 4:
            ifd += struct.pack(e + "HHI", tag, typ, len(vals)) + raw.ljust(4, b"\0")
        else:
            ifd += struct.pack(e + "HHII", tag, typ, len(vals), extra_at + len(extra))
            extra += raw
    ifd += struct.pack(e + "I", 0)
    extra = extra.ljust(data_at - extra_at, b"\0")
    with open(path, "wb") as f:
        f.write((b"MM\0*" if big_endian else b"II*\0") + struct.pack(e + "I", head) + ifd + extra + b"".join(blocks))

def lzw_encode(data):
    """TIFF's LZW: 9 to 12-bit codes, high bit first, Clear 256 and EOI
    257, a wider code once the encoder's next entry is 2**n (the decoder,
    an entry behind, then sees 2**n - 1: TIFF's "early change"), Clear
    again when the table is full."""
    out, acc, nacc = bytearray(), 0, 0
    def put(code, width):
        nonlocal acc, nacc
        acc = (acc << width) | code
        nacc += width
        while nacc >= 8:
            nacc -= 8
            out.append((acc >> nacc) & 255)
    table = {bytes([i]): i for i in range(256)}
    nxt, width = 258, 9
    put(256, width)
    w = b""
    for byte in data:
        wk = w + bytes([byte])
        if wk in table:
            w = wk
            continue
        put(table[w], width)
        table[wk] = nxt
        nxt += 1
        if nxt == (1 << width) and width < 12:
            width += 1
        elif nxt == 4094:
            put(256, width)
            table = {bytes([i]): i for i in range(256)}
            nxt, width = 258, 9
        w = bytes([byte])
    if w:
        put(table[w], width)
        nxt += 1
        if nxt == (1 << width) and width < 12:
            width += 1
    put(257, width)
    if nacc:
        out.append((acc << (8 - nacc)) & 255)
    return bytes(out)

def packbits_encode(data):
    out, i = bytearray(), 0
    while i < len(data):
        run = 1
        while i + run < len(data) and run < 128 and data[i + run] == data[i]:
            run += 1
        if run >= 2:
            out += bytes([257 - run, data[i]])
            i += run
        else:
            j = i
            while j < len(data) and j - i < 128 and not (j + 1 < len(data) and data[j + 1] == data[j]):
                j += 1
            j = max(j, i + 1)
            out += bytes([j - i - 1]) + data[i:j]
            i = j
    return bytes(out)

CODECS = {"lzw": (5, lzw_encode), "zip": (8, zlib.compress), "packbits": (32773, packbits_encode)}

def rgba_of_tiff2rgba(path):
    """libtiff's RGBA for PATH, as (rgba at 8, at 16): its 8 bits, times 257."""
    r = subprocess.run(["tiff2rgba", "-c", "none", path, f"{tmp}/rgba.tif"], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"tiff2rgba refused {path}: {r.stderr.strip()[:200]}")
    a = tifffile.imread(f"{tmp}/rgba.tif").astype(np.int64)
    return a, a * 257

def add_known(name, rgba8, rgba16):
    sources[name] = (None, rgba8, rgba16)

YW, YH = 67, 45   # not a whole number of units, either way

def ycbcr_blocks(ys, cbs, crs, hs, vs, block_w, block_h):
    """The blocks of a subsampled YCbCr image: units of hs by vs Y samples, then Cb and Cr."""
    blocks = []
    across = (YW + block_w - 1) // block_w
    down = (YH + block_h - 1) // block_h
    for by in range(down):
        for bx in range(across):
            out = bytearray()
            rows = block_h if block_w != YW else min(block_h, YH - by * block_h)
            for uy in range(0, (rows + vs - 1) // vs * vs, vs):
                for ux in range(0, (block_w + hs - 1) // hs * hs, hs):
                    gx, gy = bx * block_w + ux, by * block_h + uy
                    for j in range(vs):
                        for i in range(hs):
                            x_, y_ = min(gx + i, YW - 1), min(gy + j, YH - 1)
                            out.append(int(ys[y_, x_]))
                    cx, cy = min(gx // hs, cbs.shape[1] - 1), min(gy // vs, cbs.shape[0] - 1)
                    out += bytes([int(cbs[cy, cx]), int(crs[cy, cx])])
            blocks.append(bytes(out))
    return blocks

ycc_y = ((np.mgrid[0:YH, 0:YW][1] * 3 + np.mgrid[0:YH, 0:YW][0] * 5) % 256)
ycc_y = np.where(rng.random((YH, YW)) < 0.3, rng.integers(0, 256, (YH, YW)), ycc_y)

def ycbcr_case(name, hs, vs, layout, luma=None, ref=None, compression=None):
    cw, ch = (YW + hs - 1) // hs, (YH + vs - 1) // vs
    cbs = rng.integers(0, 256, (ch, cw))
    crs = rng.integers(0, 256, (ch, cw))
    bw, bh = (16, 16) if layout == "tiles" else (YW, 8 if vs <= 2 else 8)
    blocks = ycbcr_blocks(ycc_y, cbs, crs, hs, vs, bw, bh)
    tags = [(256, 3, [YW]), (257, 3, [YH]), (258, 3, [8, 8, 8]), (259, 3, [1]), (262, 3, [6]),
            (277, 3, [3]), (284, 3, [1]), (530, 3, [hs, vs])]
    if luma:
        tags.append((529, 5, luma))
    if ref:
        tags.append((532, 5, ref))
    path = f"{out}/{name}.tif"
    write_tiff(path, tags, blocks, YW, YH, *((bw, bh) if layout == "tiles" else (None, bh)))
    r8, r16 = rgba_of_tiff2rgba(path)
    as_libtiff_reads = r8   # its reading of this very file, to check the compressed copies by
    if layout == "strips":
        # The same pixels in tiles, which libtiff reads by another path. In
        # strips it reads rows * TIFFScanlineSize bytes of each, and that
        # size is a row of units divided by vs, rounded down: where a row of
        # units is not a whole number of vs bytes (4 by 4 at this width) it
        # reads the strip short and draws the last unit of a row from
        # whatever its buffer held. There the tiles are the reference.
        write_tiff(f"{tmp}/as-tiles.tif", tags, ycbcr_blocks(ycc_y, cbs, crs, hs, vs, 16, 16), YW, YH, 16, 16)
        t8, t16 = rgba_of_tiff2rgba(f"{tmp}/as-tiles.tif")
        unit_row = (YW + hs - 1) // hs * (hs * vs + 2)
        if unit_row % vs:
            print(f"{name}: libtiff reads its strips short; the reference is the same pixels in tiles")
            r8, r16 = t8, t16
        else:
            assert (r8 == t8).all(), name
    add_known(name, r8, r16)
    add_line(name, name)
    # Compressed here: tiffcp writes YCbCr out as RGB.
    for c in compression or []:
        cname = f"{name}-{c}"
        number, encode = CODECS[c]
        ctags = [(259, 3, [number]) if t == 259 else (t, ty, v) for t, ty, v in tags]
        write_tiff(f"{out}/{cname}.tif", ctags, [encode(b_) for b_ in blocks], YW, YH,
                   *((bw, bh) if layout == "tiles" else (None, bh)), big_endian=(c == "packbits"))
        c8, _ = rgba_of_tiff2rgba(f"{out}/{cname}.tif")
        assert (c8 == as_libtiff_reads).all(), cname   # the same pixels, as libtiff reads them
        add_line(cname, name)

for hs, vs in ((1, 1), (2, 1), (2, 2), (4, 1), (4, 2), (4, 4), (1, 2)):
    for layout in ("strips", "tiles"):
        ycbcr_case(f"ycbcr{hs}{vs}-{layout}", hs, vs, layout,
                   compression=["lzw", "zip", "packbits"] if layout == "strips" else ["lzw"])
REC709 = [(2126, 10000), (7152, 10000), (722, 10000)]
STUDIO = [(16, 1), (235, 1), (128, 1), (240, 1), (128, 1), (240, 1)]
ycbcr_case("ycbcr22-rec709-studio", 2, 2, "strips", luma=REC709, ref=STUDIO)
ycbcr_case("ycbcr11-studio", 1, 1, "strips", ref=STUDIO)
# The odd ones: a black equal to its white (no division), white below black, a range far past 4096.
ycbcr_case("ycbcr22-flat-range", 2, 2, "strips", ref=[(0, 1), (255, 1), (128, 1), (128, 1), (200, 1), (100, 1)])
ycbcr_case("ycbcr21-wide-range", 2, 1, "tiles", ref=[(0, 1), (1, 10), (128, 1), (129, 1), (0, 1), (2000000000, 1)],
           luma=[(1, 3), (1, 4), (5, 2)])
# Planar (separate) YCbCr: libtiff reads it without subsampling only.
def ycbcr_planar(name):
    cbs, crs = rng.integers(0, 256, (YH, YW)), rng.integers(0, 256, (YH, YW))
    planes = [bytes(np.ascontiguousarray(p).astype(np.uint8).tobytes()) for p in (ycc_y, cbs, crs)]
    tags = [(256, 3, [YW]), (257, 3, [YH]), (258, 3, [8, 8, 8]), (259, 3, [1]), (262, 3, [6]),
            (277, 3, [3]), (284, 3, [2]), (530, 3, [1, 1])]
    path = f"{out}/{name}.tif"
    write_tiff(path, tags, planes, YW, YH, None, YH)
    r8, r16 = rgba_of_tiff2rgba(path)
    add_known(name, r8, r16)
    add_line(name, name)
ycbcr_planar("ycbcr11-separate")

def lab(name, bits, icc=False, white=None):
    L = rng.integers(0, 1 << bits, (H, W))
    A = rng.integers(0, 1 << bits, (H, W))
    B = rng.integers(0, 1 << bits, (H, W))
    L.reshape(-1)[:4] = [0, (1 << bits) - 1, 1 << (bits - 1), 7]
    dt = np.uint16 if bits == 16 else np.uint8
    data = np.stack([L, A, B], -1).astype(dt)
    extra = [(318, 5, white, True)] if white else []
    def write(path, photometric):
        tags = [(256, 3, [W]), (257, 3, [H]), (258, 3, [bits] * 3), (259, 3, [1]), (262, 3, [photometric]),
                (277, 3, [3]), (284, 3, [1])] + ([(318, 5, white)] if white else [])
        write_tiff(path, tags, [data.tobytes()], W, H, None, H)
    path = f"{out}/{name}.tif"
    write(path, 9 if icc else 8)
    if icc:
        # The same pixels as CIE L*a*b*: a* and b* two's complement, for tiff2rgba.
        half = 1 << (bits - 1)
        data[..., 1:] ^= half
        write(f"{tmp}/as-cielab.tif", 8)
        r8, r16 = rgba_of_tiff2rgba(f"{tmp}/as-cielab.tif")
    else:
        r8, r16 = rgba_of_tiff2rgba(path)
    add_known(name, r8, r16)
    add_line(name, name)
    if not icc:
        for c in ("lzw", "zip"):
            r = subprocess.run(["tiffcp", "-c", c, path, f"{out}/{name}-{c}.tif"], capture_output=True, text=True)
            if r.returncode == 0:
                assert (rgba_of_tiff2rgba(f"{out}/{name}-{c}.tif")[0] == r8).all(), name   # tiffcp kept them
                add_line(f"{name}-{c}", name)
            else:
                print("tiffcp refused", name, c, r.stderr.strip()[:120])

lab("cielab8", 8)
lab("cielab16", 16)
lab("cielab8-d65", 8, white=[(3127, 10000), (3290, 10000)])
lab("icclab8", 8, icc=True)
lab("icclab16", 16, icc=True)
# Refused: ITU L*a*b*; YCbCr with alpha; 4 down and 2 across; a white point at 0.
write_tiff(f"{out}/itulab.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 3), (259, 3, [1]), (262, 3, [10]),
                                 (277, 3, [3])], [bytes(48)], 4, 4)
lines.append("itulab unsupported")
write_tiff(f"{out}/ycbcr-alpha.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 4), (259, 3, [1]), (262, 3, [6]),
                                      (277, 3, [4]), (338, 3, [2]), (530, 3, [1, 1])], [bytes(64)], 4, 4)
lines.append("ycbcr-alpha unsupported")
write_tiff(f"{out}/ycbcr24.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 3), (259, 3, [1]), (262, 3, [6]),
                                  (277, 3, [3]), (530, 3, [2, 4])], [bytes(40)], 4, 4)
lines.append("ycbcr24 unsupported")
write_tiff(f"{out}/cielab-no-white.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 3), (259, 3, [1]),
                                          (262, 3, [8]), (277, 3, [3]), (318, 5, [(1, 3), (0, 1)])], [bytes(48)], 4, 4)
lines.append("cielab-no-white unsupported")
write_tiff(f"{out}/ycbcr-luma-green-0.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 3), (259, 3, [1]),
                                             (262, 3, [6]), (277, 3, [3]), (529, 5, [(1, 3), (0, 1), (1, 3)]),
                                             (530, 3, [1, 1])], [bytes(48)], 4, 4)
lines.append("ycbcr-luma-green-0 malformed")
write_tiff(f"{out}/ycbcr-reference-past.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 3), (259, 3, [1]),
                                              (262, 3, [6]), (277, 3, [3]), (530, 3, [1, 1]),
                                              (532, 5, [(0, 1), (255, 1), (128, 1), (255, 1), (0, 1),
                                                        (3000000000, 1)])], [bytes(48)], 4, 4)
lines.append("ycbcr-reference-past malformed")   # past 2**31, which libtiff refuses

# Pages: the second of three.
extra_pages_names = {1: "rgb8", 2: "palette8"}
case("pages-second", sources["grey8"][0], ["-c", "lzw"], page=1,
     extra_pages=[sources["rgb8"][0], sources["palette8"][0]])
# What is refused for now.
# CCITT fax, from the bilevel picture (67 across: rows end inside a byte), and
# from a wide one whose runs need the make-up codes, the extended ones too.
from PIL import Image
wide = np.zeros((40, 2700), dtype=np.uint8)
for r in range(40):
    x, c = 0, r % 2
    while x < 2700:
        n = int(rng.choice([1, 2, 3, 7, 63, 64, 65, 130, 1800, 2561]))
        wide[r, x:x + n] = c
        x, c = x + n, 1 - c
wide[5], wide[6] = 0, 1
tifffile.imwrite(f"{tmp}/fax-wide.tif", wide, photometric="minisblack", bitspersample=1)
v = wide.astype(np.int64)
sources["fax-wide"] = (f"{tmp}/fax-wide.tif",
                       np.stack([v * 255] * 3 + [np.full_like(v, 255)], -1),
                       np.stack([v * 65535] * 3 + [np.full_like(v, 65535)], -1))
assert (rgba_of_tiff2rgba(f"{tmp}/fax-wide.tif")[0] == sources["fax-wide"][1]).all()
for stem, sname in (("fax", "grey1"), ("fax-wide", "fax-wide")):
    src = sources[sname][0]
    for tag, args in (("g3", ["-c", "g3"]), ("g3-2d", ["-c", "g3:2d"]), ("g3-2d-fill", ["-c", "g3:2d:fill"]),
                      ("g4", ["-c", "g4"]), ("g4-strips", ["-c", "g4", "-r", "7"]),
                      ("g4-lsb2msb", ["-c", "g4", "-f", "lsb2msb"]),
                      ("g3-2d-tiles", ["-c", "g3:2d", "-t", "-w", "32", "-l", "16"])):
        path = f"{out}/{stem}-{tag}.tif"
        r = subprocess.run(["tiffcp", *args, src, path], capture_output=True, text=True)
        if r.returncode != 0:
            print("tiffcp refused", stem, tag, r.stderr.strip()[:120])
            continue
        assert (rgba_of_tiff2rgba(path)[0] == sources[sname][1]).all(), (stem, tag)
        add_line(f"{stem}-{tag}", sname)
    # Modified Huffman (compression 2), which tiffcp does not write: Pillow's libtiff does.
    path = f"{out}/{stem}-rle.tif"
    Image.open(src).save(path, compression="tiff_ccitt")
    with tifffile.TiffFile(path) as t:
        assert t.pages[0].compression == 2, stem
    assert (rgba_of_tiff2rgba(path)[0] == sources[sname][1]).all(), (stem, "rle")
    add_line(f"{stem}-rle", sname)
# JPEG (compression 7): each strip or tile a JPEG stream after JPEGTables,
# against libtiff's RGBA reader (libjpeg's pixels). tiffcp writes YCbCr at
# 2 by 2 unless asked for RGB (":r"); strips in whole MCUs.
for name, sname, args in (("jpeg", "rgb8", ["-c", "jpeg", "-r", "16"]),
                          ("jpeg-q30", "rgb8", ["-c", "jpeg:30", "-r", "32"]),
                          ("jpeg-one-strip", "rgb8", ["-c", "jpeg:95", "-r", "48"]),
                          ("jpeg-rgb", "rgb8", ["-c", "jpeg:r", "-r", "16"]),
                          ("jpeg-tiles", "rgb8", ["-c", "jpeg", "-t", "-w", "32", "-l", "16"]),
                          ("jpeg-rgb-tiles", "rgb8", ["-c", "jpeg:r:50", "-t", "-w", "16", "-l", "16"]),
                          ("jpeg-grey", "grey8", ["-c", "jpeg", "-r", "8"]),
                          ("jpeg-grey-tiles", "grey8", ["-c", "jpeg", "-t", "-w", "16", "-l", "32"]),
                          ("jpeg-big-endian", "rgb8", ["-B", "-c", "jpeg", "-r", "16"])):
    path = f"{out}/{name}.tif"
    r = subprocess.run(["tiffcp", *args, sources[sname][0], path], capture_output=True, text=True)
    if r.returncode != 0:
        print("tiffcp refused", name, r.stderr.strip()[:120])
        continue
    r8, r16 = rgba_of_tiff2rgba(path)
    add_known(name, r8, r16)
    add_line(name, name)
# Old-style JPEG (compression 6) is refused, and JPEG with alpha.
write_tiff(f"{out}/jpeg-old-style.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8]), (259, 3, [6]), (262, 3, [1]),
                                         (277, 3, [1])], [bytes(16)], 4, 4)
lines.append("jpeg-old-style unsupported")
write_tiff(f"{out}/jpeg-alpha.tif", [(256, 3, [4]), (257, 3, [4]), (258, 3, [8] * 4), (259, 3, [7]), (262, 3, [2]),
                                     (277, 3, [4]), (338, 3, [2])], [bytes(64)], 4, 4)
lines.append("jpeg-alpha unsupported")
case("zstd", sources["rgb8"][0], ["-c", "zstd"], status="unsupported")
# Inks that are not CMYK (InkSet 2), and complex samples (SampleFormat 6).
tifffile.imwrite(f"{out}/cmyk-other-inks.tif", tifffile.imread(sources["cmyk8"][0]), photometric="separated",
                 extratags=[(332, "H", 1, 2, True)])
lines.append("cmyk-other-inks unsupported")
tifffile.imwrite(f"{out}/complex.tif", np.zeros((4, 4), dtype=np.complex64))
lines.append("complex unsupported")

for f in os.listdir(tmp):
    os.remove(f"{tmp}/{f}")
os.rmdir(tmp)
with open(f"{out}/cases.txt", "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "cases")
