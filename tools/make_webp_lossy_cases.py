"""Make tests/data/webp_lossy: lossy WebP files (VP8, and VP8 with an ALPH
chunk), each with its 8-bit RGBA pixels as libwebp decodes them (through
Pillow).

Pillow sets only a lossy file's quality and method, so the files are
encoded here through the system's libwebp (ctypes, the WebPConfig and
WebPPicture of webp/encode.h, ABI 0x0210), where every option VP8 has is
reachable: the loop filter off, simple or normal at each strength and
sharpness, one to four segments, one to eight token partitions, every
quality and method, and the alpha plane raw or compressed, filtered or not,
at full or reduced quality. Sizes run from 1x1 through sizes that are not
a whole number of macroblocks to a 640x480 photograph.

Then the files that must be refused: a damaged frame header, a frame that
is not a key frame, partitions past the chunk, and damaged alpha.

expected.txt: "NAME ok" (NAME.rgba holds the pixels) or "NAME refused".

    python3 -I tools/make_webp_lossy_cases.py tests/data/webp_lossy
    (needs Pillow with WebP, and libwebp.so.7 with ABI 0x0210)
"""
import ctypes, io, os, random, struct, sys
from PIL import Image

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
lines = []
rng = random.Random(2030)
webp = ctypes.CDLL("libwebp.so.7")
ABI = 0x0210


class Config(ctypes.Structure):
    _fields_ = [(n, t) for n, t in [
        ("lossless", ctypes.c_int), ("quality", ctypes.c_float), ("method", ctypes.c_int),
        ("image_hint", ctypes.c_int), ("target_size", ctypes.c_int), ("target_PSNR", ctypes.c_float),
        ("segments", ctypes.c_int), ("sns_strength", ctypes.c_int), ("filter_strength", ctypes.c_int),
        ("filter_sharpness", ctypes.c_int), ("filter_type", ctypes.c_int), ("autofilter", ctypes.c_int),
        ("alpha_compression", ctypes.c_int), ("alpha_filtering", ctypes.c_int),
        ("alpha_quality", ctypes.c_int), ("pass_", ctypes.c_int), ("show_compressed", ctypes.c_int),
        ("preprocessing", ctypes.c_int), ("partitions", ctypes.c_int), ("partition_limit", ctypes.c_int),
        ("emulate_jpeg_size", ctypes.c_int), ("thread_level", ctypes.c_int), ("low_memory", ctypes.c_int),
        ("near_lossless", ctypes.c_int), ("exact", ctypes.c_int), ("use_delta_palette", ctypes.c_int),
        ("use_sharp_yuv", ctypes.c_int), ("qmin", ctypes.c_int), ("qmax", ctypes.c_int)]]


P = ctypes.c_void_p
U32 = ctypes.c_uint32


class Picture(ctypes.Structure):
    _fields_ = [
        ("use_argb", ctypes.c_int), ("colorspace", ctypes.c_int), ("width", ctypes.c_int),
        ("height", ctypes.c_int), ("y", P), ("u", P), ("v", P), ("y_stride", ctypes.c_int),
        ("uv_stride", ctypes.c_int), ("a", P), ("a_stride", ctypes.c_int), ("pad1", U32 * 2),
        ("argb", P), ("argb_stride", ctypes.c_int), ("pad2", U32 * 3), ("writer", P),
        ("custom_ptr", P), ("extra_info_type", ctypes.c_int), ("extra_info", P), ("stats", P),
        ("error_code", ctypes.c_int), ("progress_hook", P), ("user_data", P), ("pad3", U32 * 3),
        ("pad4", P), ("pad5", P), ("pad6", U32 * 8), ("memory_", P), ("memory_argb_", P),
        ("pad7", P * 2)]


class MemoryWriter(ctypes.Structure):
    _fields_ = [("mem", ctypes.POINTER(ctypes.c_uint8)), ("size", ctypes.c_size_t),
                ("max_size", ctypes.c_size_t), ("pad", U32 * 1)]


webp.WebPMemoryWrite.restype = ctypes.c_int
write_fn = ctypes.cast(webp.WebPMemoryWrite, P).value


def encode(im, **opts):
    """im, encoded lossy with the options given (WebPConfig field names)."""
    im = im.convert("RGBA")
    cfg = Config()
    assert webp.WebPConfigInitInternal(ctypes.byref(cfg), 0, ctypes.c_float(opts.get("quality", 75)), ABI)
    for k, v in opts.items():
        setattr(cfg, k, v)
    assert webp.WebPValidateConfig(ctypes.byref(cfg)), opts
    pic = Picture()
    assert webp.WebPPictureInitInternal(ctypes.byref(pic), ABI)
    pic.width, pic.height = im.size
    raw = im.tobytes()
    assert webp.WebPPictureImportRGBA(ctypes.byref(pic), raw, 4 * im.width)
    wr = MemoryWriter()
    webp.WebPMemoryWriterInit(ctypes.byref(wr))
    pic.writer = write_fn
    pic.custom_ptr = ctypes.cast(ctypes.pointer(wr), P).value
    ok_ = webp.WebPEncode(ctypes.byref(cfg), ctypes.byref(pic))
    data = ctypes.string_at(wr.mem, wr.size)
    webp.WebPMemoryWriterClear(ctypes.byref(wr))
    webp.WebPPictureFree(ctypes.byref(pic))
    assert ok_, ("encode failed", pic.error_code)
    return data


def chunks(data):
    """The chunks of a RIFF file: (tag, payload offset, size)."""
    pos, found = 12, []
    while pos + 8 <= len(data):
        tag, size = data[pos:pos + 4], struct.unpack("<I", data[pos + 4:pos + 8])[0]
        found.append((tag, pos + 8, size))
        pos += 8 + size + size % 2
    return found


def alpha_header(data):
    for tag, at, _ in chunks(data):
        if tag == b"ALPH":
            return data[at]
    return None


def ok(name, data):
    assert any(t == b"VP8 " for t, _, _ in chunks(data)), name
    with open(os.path.join(out, name + ".webp"), "wb") as f:
        f.write(data)
    rgba = Image.open(io.BytesIO(data)).convert("RGBA")
    with open(os.path.join(out, name + ".rgba"), "wb") as f:
        f.write(rgba.tobytes())
    lines.append(name + " ok")


def save(name, im, **opts):
    data = encode(im, **opts)
    ok(name, data)
    return data


def refused(name, data):
    with open(os.path.join(out, name + ".webp"), "wb") as f:
        f.write(data)
    lines.append(name + " refused")


def noise(w, h, alpha=False):
    im = Image.new("RGBA", (w, h))
    im.putdata([(rng.randrange(256), rng.randrange(256), rng.randrange(256),
                 rng.randrange(256) if alpha else 255) for _ in range(w * h)])
    return im


def gradient(w, h, alpha=None):
    im = Image.new("RGBA", (w, h))
    im.putdata([(x * 255 // max(1, w - 1), y * 255 // max(1, h - 1), (x + y) * 3 % 256,
                 alpha(x, y) if alpha else 255)
                for y in range(h) for x in range(w)])
    return im


def photo(size=None):
    """A real photograph, from the JPEG test data, if one is there."""
    d = os.path.join(os.path.dirname(out.rstrip("/")), "jpeg")
    for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
        if f.endswith(".jpg"):
            try:
                im = Image.open(os.path.join(d, f)).convert("RGB")
            except Exception:
                continue
            if im.width >= 64 and im.height >= 64:
                return im.resize(size) if size else im
    return gradient(*(size or (97, 61)))


def with_alpha(im, f):
    im = im.convert("RGBA")
    px = im.load()
    for y in range(im.height):
        for x in range(im.width):
            r, g, b, _ = px[x, y]
            px[x, y] = (r, g, b, f(x, y))
    return im


# Sizes: one macroblock, part of one, and parts of several.
for w, h in [(1, 1), (2, 2), (3, 5), (15, 15), (16, 16), (17, 17), (31, 33), (1, 40), (40, 1), (100, 3)]:
    save(f"photo_{w}x{h}", photo((w, h)))
    save(f"noise_{w}x{h}", noise(w, h), quality=60)

# Quality and method.
for q in (0, 5, 25, 50, 75, 90, 100):
    save(f"photo_q{q}", photo((96, 80)), quality=q)
for m in range(7):
    save(f"photo_m{m}", photo((88, 72)), method=m)
    save(f"grad_m{m}", gradient(70, 50), method=m, quality=80)

# The loop filter: off, simple, normal; strength and sharpness.
pic = photo((80, 64))
save("filter_off", pic, filter_strength=0, autofilter=0)
for t in (0, 1):
    kind = "simple" if t == 0 else "normal"
    for s in (10, 40, 80, 100):
        save(f"filter_{kind}_{s}", pic, filter_type=t, filter_strength=s, quality=40)
    for sh in (0, 3, 7):
        save(f"filter_{kind}_sharp{sh}", pic, filter_type=t, filter_strength=60, filter_sharpness=sh, quality=30)
    save(f"filter_{kind}_auto", pic, filter_type=t, autofilter=1, quality=50)



def filter_levels(data):
    """The loop filter levels a frame uses, each segment's for each kind of
    macroblock, read from its first partition (RFC 6386, sections 7, 9.3,
    9.6), as libwebp's PrecomputeFilterStrengths works them out."""
    at = next(p for t, p, _ in chunks(data) if t == b"VP8 ") + 10
    buf, state = data[at:], {"value": 0, "range": 255, "count": -8, "pos": 0}

    def bit(prob):
        s = state
        split = 1 + (((s["range"] - 1) * prob) >> 8)
        while s["count"] < 0:
            s["value"] = (s["value"] << 8) | (buf[s["pos"]] if s["pos"] < len(buf) else 0)
            s["pos"] += 1
            s["count"] += 8
        big = split << s["count"]
        if s["value"] >= big:
            s["value"] -= big
            s["range"] -= split
            b = 1
        else:
            s["range"] = split
            b = 0
        while s["range"] < 128:
            s["range"] <<= 1
            s["count"] -= 1
        return b

    def value(n):
        v = 0
        for _ in range(n):
            v = 2 * v + bit(128)
        return v

    def signed(n):
        v = value(n)
        return -v if value(1) else v

    def optional(n):
        return signed(n) if value(1) else 0

    value(2)                     # colour space, clamping
    use_segment, absolute, strength = value(1), True, [0] * 4
    if use_segment:
        update_map = value(1)
        if value(1):
            absolute = bool(value(1))
            [optional(7) for _ in range(4)]
            strength = [optional(6) for _ in range(4)]
        if update_map:
            [value(8) for _ in range(3) if value(1)]
    value(1)                     # simple
    level, _sharpness = value(6), value(3)
    ref, mode = [0] * 4, [0] * 4
    use_delta = value(1)
    if use_delta and value(1):
        ref = [optional(6) for _ in range(4)]
        mode = [optional(6) for _ in range(4)]
    found = set()
    for seg in range(4 if use_segment else 1):
        base = level if not use_segment else strength[seg] if absolute else strength[seg] + level
        for i4 in (0, 1):
            lv = base + (ref[0] + (mode[0] if i4 else 0) if use_delta else 0)
            found.add(max(0, min(63, lv)))
    return found


# The normal filter's edge-variance threshold changes at levels 15 and
# 40: files that use each, found by trying the encoder's settings.
wanted = {15, 40}
for q in range(100, -1, -10):
    for s_ in range(10, 101, 10):
        if not wanted:
            break
        data = encode(pic, filter_type=1, filter_strength=s_, segments=4, sns_strength=80, quality=q)
        hit = wanted & filter_levels(data)
        if hit:
            wanted -= hit
            ok("filter_normal_level" + "_".join(str(h) for h in sorted(hit)), data)
assert not wanted, ("filter levels not reached", wanted)

# Segments, noise shaping, token partitions.
for seg in (1, 2, 3, 4):
    save(f"segments{seg}", photo((96, 96)), segments=seg, sns_strength=80)
for sns in (0, 50, 100):
    save(f"sns{sns}", photo((64, 64)), sns_strength=sns)
for p in (1, 2, 3):
    save(f"partitions{p}", photo((48, 160)), partitions=p)
save("sharp_yuv", photo((50, 40)), use_sharp_yuv=1)
save("dithered", photo((50, 40)), preprocessing=2)
save("flat", Image.new("RGB", (33, 20), (200, 30, 90)))
save("black", Image.new("RGB", (16, 16), (0, 0, 0)))
save("white", Image.new("RGB", (17, 15), (255, 255, 255)))
save("big_photo", photo((640, 480)), quality=85, method=4)
save("odd_photo", photo((333, 217)), quality=70, partitions=2)

# Alpha: raw and compressed, each filter, full and reduced quality. The
# encoder chooses the filter itself, so patterns are tried until each of
# the four has been written in both forms.
patterns = [
    lambda x, y: (x * 9 + y * 4) % 256,
    lambda x, y: 255 if (x // 4 + y // 4) % 2 else 0,
    lambda x, y: y * 6 % 256,
    lambda x, y: x * 6 % 256,
    lambda x, y: (x * y) % 256,
    lambda x, y: rng.randrange(256),
    lambda x, y: 0 if x < 10 else 255,
    lambda x, y: 0 if y < 10 else 255,
    lambda x, y: min(255, (x * x + y * y) // 8),
]
seen = set()
for comp in (0, 1):
    for filt in (0, 1, 2):
        for i, f in enumerate(patterns):
            base = with_alpha(photo((41, 37)), f)
            data = encode(base, alpha_compression=comp, alpha_filtering=filt)
            h = alpha_header(data)
            key = (h & 3, (h >> 2) & 3)
            if key not in seen:
                seen.add(key)
                ok(f"alpha_c{key[0]}_f{key[1]}_p{i}", data)
assert all((1, f) in seen for f in range(4)), ("missing alpha filters", sorted(seen))


def filtered(alpha, w, h, method):
    """The alpha plane filtered as RFC 9649 section 5.2.3 says, by method."""
    def pred(x, y):
        if x == 0 and y == 0:
            return 0
        if y == 0:
            return alpha[x - 1]
        if x == 0:
            return alpha[(y - 1) * w]
        left, top, tl = alpha[y * w + x - 1], alpha[(y - 1) * w + x], alpha[(y - 1) * w + x - 1]
        return [None, left, top, min(255, max(0, left + top - tl))][method]
    return bytes((alpha[y * w + x] - (pred(x, y) if method else 0)) % 256 for y in range(h) for x in range(w))


def replace_alpha(data, payload):
    """data with its ALPH chunk's payload replaced."""
    at, size = next((p, s) for t, p, s in chunks(data) if t == b"ALPH")
    pad = b"\0" if len(payload) % 2 else b""
    body = data[12:at - 4] + struct.pack("<I", len(payload)) + payload + pad + data[at + size + size % 2:]
    return b"RIFF" + struct.pack("<I", 4 + len(body)) + b"WEBP" + body


# Raw alpha is never filtered by the encoder: the filtered planes are
# written here, and libwebp's decoding of them is the expected image.
for method in range(4):
    for i, (w, h) in enumerate([(41, 37), (1, 9), (9, 1)]):
        base = with_alpha(photo((w, h)), patterns[(method + i) % 6])
        data = encode(base, alpha_compression=0)
        plane = list(base.getchannel("A").tobytes())
        ok(f"alpha_raw_f{method}_{w}x{h}", replace_alpha(data, bytes([method << 2]) + filtered(plane, w, h, method)))
for aq in (0, 30, 70):
    data = save(f"alpha_q{aq}", with_alpha(photo((45, 30)), patterns[0]), alpha_quality=aq)
    assert alpha_header(data) is not None
save("alpha_noise", noise(23, 19, alpha=True), quality=50)
save("alpha_1x1", with_alpha(photo((1, 1)), lambda x, y: 77))
save("alpha_big", with_alpha(photo((300, 200)), patterns[8]), quality=60)

# The extended container without alpha: an ICC profile to step over.
plain = encode(photo((30, 20)))
vp8 = next((at - 8, size) for t, at, size in chunks(plain) if t == b"VP8 ")
body = plain[vp8[0]:]
icc = b"\0" * 37 + b"\0"
vp8x = b"VP8X" + struct.pack("<I", 10) + bytes([0x20, 0, 0, 0]) + struct.pack("<I", 29)[:3] + struct.pack("<I", 19)[:3]
ext = vp8x + b"ICCP" + struct.pack("<I", 37) + icc + body
ok("icc", b"RIFF" + struct.pack("<I", 4 + len(ext)) + b"WEBP" + ext)

# Refused.
good = open(os.path.join(out, "photo_q75.webp"), "rb").read()
f0 = 20   # the frame's first byte, in a simple file
refused("cut_frame", good[:f0 + 8])
refused("cut_partition", good[:len(good) // 2])
refused("bad_start_code", good[:f0 + 3] + b"\x9d\x01\x2b" + good[f0 + 6:])
refused("not_key_frame", good[:f0] + bytes([good[f0] | 1]) + good[f0 + 1:])
refused("not_shown", good[:f0] + bytes([good[f0] & ~0x10]) + good[f0 + 1:])
refused("bad_version", good[:f0] + bytes([(good[f0] & ~0x0E) | 0x0E]) + good[f0 + 1:])
bits = good[f0] | good[f0 + 1] << 8 | good[f0 + 2] << 16
big = (bits & 0x1F) | (0x7FFFF << 5)
refused("partition_past_chunk", good[:f0] + bytes([big & 255, big >> 8 & 255, big >> 16]) + good[f0 + 3:])
refused("zero_width", good[:f0 + 6] + b"\0\0" + good[f0 + 8:])
a = open(os.path.join(out, "alpha_q0.webp"), "rb").read()
at = next(p for t, p, _ in chunks(a) if t == b"ALPH")
refused("alpha_reserved_bits", a[:at] + bytes([a[at] | 0xC0]) + a[at + 1:])
refused("alpha_method_2", a[:at] + bytes([(a[at] & ~3) | 2]) + a[at + 1:])
raw = next(n for n in lines if n.startswith("alpha_c0_"))
r = open(os.path.join(out, raw.split()[0] + ".webp"), "rb").read()
rat, rsize = next((p, s) for t, p, s in chunks(r) if t == b"ALPH")
cut = r[:rat - 4] + struct.pack("<I", 9) + r[rat:rat + 9] + b"\0" + r[rat + rsize + rsize % 2:]
refused("alpha_raw_short", b"RIFF" + struct.pack("<I", len(cut) - 8) + cut[8:])
refused("canvas_mismatch", ext and (b"RIFF" + struct.pack("<I", 4 + len(ext)) + b"WEBP"
                                     + ext.replace(vp8x, vp8x[:12] + struct.pack("<I", 30)[:3] + vp8x[15:], 1)))

with open(os.path.join(out, "expected.txt"), "w") as f:
    f.write("\n".join(lines) + "\n")
print(len(lines), "files;", "alpha (method, filter) seen:", sorted(seen))
