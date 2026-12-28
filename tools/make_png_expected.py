"""Make tests/data/pngsuite/expected.txt and each image's .rgba: the pixels
pypng (an independent, pure-Python PNG decoder) reads, as 8-bit RGBA by
Pictura's rules:

- 16-bit samples keep their high byte; 1, 2 and 4-bit samples are scaled
  to 0 .. 255 exactly (times 255, 85 or 17).
- tRNS makes a palette entry's alpha, or the one key colour transparent.
- No gamma, sBIT or colour-space correction.

A file pypng refuses is listed as refused; the x*.png files are the suite's
deliberately broken ones.

    python3 -I tools/make_png_expected.py tests/data/pngsuite   (needs pypng)
"""
import glob, os, sys
import png

out = sys.argv[1]
lines = []
for path in sorted(glob.glob(f"{out}/*.png")):
    name = os.path.basename(path)[:-4]
    try:
        w, h, rows, info = png.Reader(filename=path).read()
        rows = [list(r) for r in rows]
    except Exception as e:   # pypng refuses it
        lines.append(f"{name} refused")
        continue
    d = info["bitdepth"]
    to8 = (lambda v: v >> 8) if d == 16 else (lambda v: v * 255 // ((1 << d) - 1))
    planes = info["planes"]
    pixels = bytearray()
    palette = info.get("palette")
    key = info.get("transparent")
    if key is not None and not isinstance(key, tuple):
        key = (key,)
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
    with open(f"{out}/{name}.rgba", "wb") as f:
        f.write(pixels)
    lines.append(f"{name} {w} {h}")
with open(f"{out}/expected.txt", "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "images,", sum(l.endswith("refused") for l in lines), "refused")
