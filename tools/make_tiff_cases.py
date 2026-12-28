"""Make tests/data/tiff: TIFF files of known pixels, and cases.txt.

Each source picture is made here, so its pixels are known exactly; it is
written uncompressed by tifffile and then rewritten by libtiff's tiffcp in
other compressions, layouts and byte orders. A case is right when Pictura
gives the known pixels back, by these rules:

- RGBA out, 8 or 16 bits a sample. From 16 bits to 8, the high byte; from
  8 to 16, times 257; 1, 2 and 4-bit samples scaled exactly (times 255,
  85 or 17; or 65535, 21845 or 4369).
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

def add(name, write, rgba_of):
    path = f"{tmp}/{name}.tif"
    write(path)
    sources[name] = (path, rgba_of(8), rgba_of(16))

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

def crc(a, to):
    dtype = ">u2" if to == 16 else "u1"   # 16-bit samples big-endian, as Pictura gives them as bytes
    return zlib.crc32(np.ascontiguousarray(a).astype(dtype).tobytes())

lines = []

def add_line(name, sname, page=0):
    _, r8, r16 = sources[sname]
    x, y, w, h = REGION
    lines.append(" ".join([name, "ok", str(W), str(H), str(page)]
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
    lines.append(" ".join([name, "ok", str(W), str(H), str(page)]
                          + [f"{crc(r8, 8):08x}", f"{crc(r16, 16):08x}",
                             f"{crc(r8[y:y + h, x:x + w], 8):08x}", f"{crc(r16[y:y + h, x:x + w], 16):08x}"]))

layouts = {"strips": ["-s", "-r", "7"], "tiles": ["-t", "-w", "16", "-l", "16"]}
for sname, (src, _, _) in sources.items():
    bits = 16 if "16" in sname else (int(sname[-1]) if sname[-1] in "1248" and "8" not in sname[-2:] else 8)
    low = sname.endswith(("1", "2", "4")) and not sname.endswith("16")
    methods = ["none", "lzw", "zip", "packbits"] + ([] if low else ["lzw:2", "zip:2"])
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

# Pages: the second of three.
extra_pages_names = {1: "rgb8", 2: "palette8"}
case("pages-second", sources["grey8"][0], ["-c", "lzw"], page=1,
     extra_pages=[sources["rgb8"][0], sources["palette8"][0]])
# What is refused for now.
case("g4", sources["grey1"][0], ["-c", "g4"], status="unsupported")
case("jpeg", sources["rgb8"][0], ["-c", "jpeg", "-r", "16"], status="unsupported")
case("zstd", sources["rgb8"][0], ["-c", "zstd"], status="unsupported")

for f in os.listdir(tmp):
    os.remove(f"{tmp}/{f}")
os.rmdir(tmp)
with open(f"{out}/cases.txt", "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "cases")
