"""Make tests/data/jpeg: JPEG files written by libjpeg-turbo's cjpeg in many
ways, and cases.txt giving, for each, the status Pictura must give it and
the CRC-32 of the RGBA pixels libjpeg-turbo's djpeg makes of it (its
defaults: the integer inverse DCT, fancy upsampling).

    python3 -I tools/make_jpeg_cases.py SOURCE.jpg tests/data/jpeg

SOURCE is a photograph to cut the test pictures from; the repository's
cases are cut from "Alone in the unspoilt wilderness" by David Marcu,
CC0 (Wikimedia Commons). Needs cjpeg, djpeg and Pillow (for the cutting).
"""
import os, subprocess, sys, tempfile, zlib, random
from PIL import Image

src, out = sys.argv[1], sys.argv[2]
photo = Image.open(src).convert("RGB")
tmp = tempfile.mkdtemp()
cases = []

def picture(w, h, grey=False):
    im = photo.resize((w * 4, h * 4)).crop((w, h, w * 2, h * 2)) if w * h < 400 else photo.resize((w, h))
    im = im.convert("L") if grey else im
    path = f"{tmp}/{w}x{h}{'g' if grey else ''}.p{'g' if grey else 'p'}m"
    im.save(path)
    return path

def expected(jpg):
    r = subprocess.run(["djpeg", jpg], capture_output=True)
    if r.returncode != 0:
        return None
    data = r.stdout
    # P5/P6 with a header of three numbers; 12-bit JPEGs come as 16-bit
    # samples to 4095, which Pictura gives shifted right by 4.
    parts = data.split(maxsplit=4)
    kind, w, h, mx = parts[0], int(parts[1]), int(parts[2]), int(parts[3])
    channels = 3 if kind == b"P6" else 1
    size = 2 if mx > 255 else 1
    pixels = data[len(data) - w * h * channels * size:]
    if size == 2:
        pixels = bytes(((pixels[i] << 8) | pixels[i + 1]) >> 4 for i in range(0, len(pixels), 2))
    rgba = bytearray()
    step = channels
    for i in range(0, len(pixels), step):
        p = pixels[i:i + step]
        rgba += (p if step == 3 else p * 3) + b"\xff"
    return w, h, zlib.crc32(bytes(rgba))

def case(name, source, *args, status=None):
    jpg = f"{out}/{name}.jpg"
    subprocess.run(["cjpeg", *args, "-outfile", jpg, source], check=True)
    e = expected(jpg)
    if status is None:
        cases.append(f"{name} ok {e[0]} {e[1]} {e[2]:08x}")
    else:
        cases.append(f"{name} {status}")

colour = {(w, h): picture(w, h) for w, h in [(211, 157), (64, 48), (17, 9), (1, 1), (8, 8), (300, 7), (5, 130)]}
grey = picture(211, 157, grey=True)

for (w, h), p in colour.items():
    for sample in ("1x1", "2x1", "2x2", "1x2", "4x1"):
        case(f"c{w}x{h}-s{sample}", p, "-sample", sample)
big = colour[(211, 157)]
for q in (1, 30, 75, 95, 100):
    case(f"q{q}", big, "-quality", str(q))
case("optimize", big, "-optimize")
case("progressive", big, "-progressive")
case("progressive-420", big, "-progressive", "-sample", "2x2")
case("progressive-422", big, "-progressive", "-sample", "2x1")
case("progressive-small", colour[(17, 9)], "-progressive", "-sample", "2x2")
case("progressive-q100", big, "-progressive", "-quality", "100")
case("restart-row", big, "-restart", "1")
case("restart-3b", big, "-restart", "3B")
case("restart-progressive", big, "-progressive", "-restart", "2B")
case("grey", grey, "-grayscale")
case("grey-progressive", grey, "-progressive")
case("grey-restart", grey, "-restart", "5B")
case("rgb", big, "-rgb")
case("rgb-progressive", big, "-rgb", "-progressive")
case("mixed-sampling", big, "-sample", "2x1,1x2,1x1")
case("luma-smaller", big, "-sample", "1x1,2x2,1x1")
case("float-dct-encoder", big, "-dct", "float")
case("baseline-tables", big, "-baseline", "-quality", "10")
case("arithmetic", big, "-arithmetic")
case("arithmetic-progressive", big, "-arithmetic", "-progressive")
case("precision-12", big, "-precision", "12")

# Broken files: truncated, and a wrong marker.
good = open(f"{out}/q75.jpg", "rb").read()
for name, data, status in [
    ("truncated-header", good[:100], "truncated"),
    ("truncated-scan", good[: len(good) // 2], "truncated"),
    ("no-soi", good[2:], "malformed"),
    ("no-eoi", good[:-2], "truncated"),
]:
    open(f"{out}/{name}.jpg", "wb").write(data)
    cases.append(f"{name} {status}")

with open(f"{out}/cases.txt", "w") as f:
    f.write("\n".join(cases) + "\n")
print(len(cases), "cases")
