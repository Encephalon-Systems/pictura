"""Make tests/data/jpeg_gaps: the JPEGs beyond tests/data/jpeg's, and
cases.txt giving, for each, the status Pictura must give it and the CRC-32
of the RGBA pixels of the reference decoder.

    python3 -I tools/make_jpeg_gap_cases.py tests/data/jpeg tests/data/jpeg_gaps

- Four components (CMYK, YCCK), written by tools/cmyk_jpeg.c through
  libjpeg: the reference is Pillow (libjpeg-turbo's samples, then its
  CMYK-to-RGB conversion), since djpeg makes no RGB of CMYK.
- Arithmetic coding, written by cjpeg -arithmetic: the reference is djpeg.
- 12-bit samples, written by cjpeg -precision 12 from 16-bit PNMs: the
  reference is djpeg's 16-bit PNM, each sample shifted right by 4, as
  Pictura gives 12-bit JPEGs in 8 bits.

The pictures are cut from tests/data/jpeg/q100.jpg as djpeg decodes it, so
nothing outside the repository is needed. Needs cjpeg, djpeg, a C compiler
with libjpeg, and Pillow.
"""
import os, subprocess, sys, tempfile, zlib
from PIL import Image

src_dir, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
tmp = tempfile.mkdtemp()
here = os.path.dirname(os.path.abspath(__file__))
encoder = f"{tmp}/cmyk_jpeg"
subprocess.run(["cc", "-O2", "-o", encoder, f"{here}/cmyk_jpeg.c", "-ljpeg"], check=True)

ppm = f"{tmp}/photo.ppm"
with open(ppm, "wb") as f:
    f.write(subprocess.run(["djpeg", f"{src_dir}/q100.jpg"], capture_output=True, check=True).stdout)
photo = Image.open(ppm).convert("RGB")

def picture(w, h, grey=False):
    im = photo.resize((w, h)) if (w, h) != photo.size else photo
    im = im.convert("L") if grey else im
    path = f"{tmp}/{w}x{h}{'g' if grey else ''}.p{'g' if grey else 'p'}m"
    im.save(path)
    return path

cases = []

def crc_of_rgba(im):
    return zlib.crc32(im.convert("RGBA").tobytes())

def four(name, source, space, sampling, mode="baseline", *extra):
    jpg = f"{out}/{name}.jpg"
    subprocess.run([encoder, source, jpg, space, sampling, mode, *extra], check=True)
    im = Image.open(jpg)
    assert im.mode == "CMYK"
    rgb = im.convert("RGB")
    cases.append(f"{name} ok {rgb.width} {rgb.height} {crc_of_rgba(rgb):08x}")

def djpeg_rgba(jpg, shift=0):
    data = subprocess.run(["djpeg", jpg], capture_output=True, check=True).stdout
    kind, w, h, mx = data.split(maxsplit=4)[:4]
    w, h, mx = int(w), int(h), int(mx)
    step = (3 if kind == b"P6" else 1) * (2 if mx > 255 else 1)
    pixels = data[len(data) - w * h * step:]
    rgba = bytearray()
    for i in range(0, len(pixels), step):
        p = pixels[i:i + step]
        if mx > 255:
            p = bytes((((p[j] << 8) | p[j + 1]) >> shift) for j in range(0, len(p), 2))
        rgba += (p if len(p) == 3 else p * 3) + b"\xff"
    return w, h, zlib.crc32(bytes(rgba))

def coded(name, source, *args, shift=0, status=None):
    jpg = f"{out}/{name}.jpg"
    subprocess.run(["cjpeg", *args, "-outfile", jpg, source], check=True)
    if status is None:
        w, h, c = djpeg_rgba(jpg, shift)
        cases.append(f"{name} ok {w} {h} {c:08x}")
    else:
        cases.append(f"{name} {status}")

sizes = [(211, 157), (17, 9), (1, 1), (300, 7), (5, 130)]
colour = {s: picture(*s) for s in sizes}
big = colour[(211, 157)]

# Four components.
for (w, h), p in colour.items():
    four(f"cmyk-{w}x{h}", p, "cmyk", "1x1,1x1,1x1,1x1")
    four(f"ycck-{w}x{h}-s2x2", p, "ycck", "2x2,1x1,1x1,2x2")
four("cmyk-s2x1", big, "cmyk", "2x1,1x1,1x1,2x1")
four("cmyk-s1x2", big, "cmyk", "1x2,1x1,1x1,1x2")
four("ycck-1x1", big, "ycck", "1x1,1x1,1x1,1x1")
four("ycck-s2x1", big, "ycck", "2x1,1x1,1x1,2x1")
four("ycck-mixed", big, "ycck", "2x2,1x2,2x1,1x1")
four("cmyk-progressive", big, "cmyk", "1x1,1x1,1x1,1x1", "progressive")
four("ycck-progressive", big, "ycck", "2x2,1x1,1x1,2x2", "progressive")
four("ycck-progressive-small", colour[(17, 9)], "ycck", "2x2,1x1,1x1,2x2", "progressive")
four("cmyk-arithmetic", big, "cmyk", "1x1,1x1,1x1,1x1", "baseline", "arithmetic")
four("ycck-arithmetic-progressive", big, "ycck", "2x2,1x1,1x1,2x2", "progressive", "arithmetic")

# Arithmetic coding.
for (w, h), p in colour.items():
    for sample in ("1x1", "2x2", "2x1"):
        coded(f"arith-{w}x{h}-s{sample}", p, "-arithmetic", "-sample", sample)
grey = picture(211, 157, grey=True)
coded("arith-grey", grey, "-arithmetic", "-grayscale")
coded("arith-grey-progressive", grey, "-arithmetic", "-progressive")
coded("arith-rgb", big, "-arithmetic", "-rgb")
for q in (1, 50, 100):
    coded(f"arith-q{q}", big, "-arithmetic", "-quality", str(q))
coded("arith-progressive", big, "-arithmetic", "-progressive")
coded("arith-progressive-420", big, "-arithmetic", "-progressive", "-sample", "2x2")
coded("arith-progressive-small", colour[(17, 9)], "-arithmetic", "-progressive", "-sample", "2x2")
coded("arith-progressive-q100", big, "-arithmetic", "-progressive", "-quality", "100")
coded("arith-restart", big, "-arithmetic", "-restart", "1")
coded("arith-restart-3b", big, "-arithmetic", "-restart", "3B")
coded("arith-restart-progressive", big, "-arithmetic", "-progressive", "-restart", "2B")
coded("arith-mixed-sampling", big, "-arithmetic", "-sample", "2x1,1x2,1x1")

# 12-bit samples: a 16-bit PNM, so the encoder keeps 12 bits of each.
def deep(w, h, grey=False):
    im = Image.open(colour[(w, h)]).convert("L" if grey else "RGB")
    path = f"{tmp}/{w}x{h}{'g' if grey else ''}-16.p{'g' if grey else 'p'}m"
    raw = im.tobytes()
    with open(path, "wb") as f:
        f.write(b"%s\n%d %d\n4095\n" % (b"P5" if grey else b"P6", w, h))
        # Spread 8 bits to 12, with a varying low nibble so all 12 count.
        f.write(b"".join(((v << 4) | ((v * 7 + i) & 15)).to_bytes(2, "big") for i, v in enumerate(raw)))
    return path

for (w, h) in sizes:
    p12 = deep(w, h)
    coded(f"p12-{w}x{h}", p12, "-precision", "12", shift=4)
    coded(f"p12-{w}x{h}-s1x1", p12, "-precision", "12", "-sample", "1x1", shift=4)
p12 = deep(211, 157)
coded("p12-grey", deep(211, 157, grey=True), "-precision", "12", "-grayscale", shift=4)
coded("p12-progressive", p12, "-precision", "12", "-progressive", shift=4)
coded("p12-progressive-420", p12, "-precision", "12", "-progressive", "-sample", "2x2", shift=4)
coded("p12-restart", p12, "-precision", "12", "-restart", "2B", shift=4)
coded("p12-rgb", p12, "-precision", "12", "-rgb", shift=4)
coded("p12-arithmetic", p12, "-precision", "12", "-arithmetic", shift=4)
for q in (1, 75, 100):
    coded(f"p12-q{q}", p12, "-precision", "12", "-quality", str(q), shift=4)

# Still refused: lossless JPEG.
coded("lossless", big, "-lossless", "1", status="unsupported")

with open(f"{out}/cases.txt", "w") as f:
    f.write("\n".join(cases) + "\n")
print(len(cases), "cases")
