"""Make tests/data/zlib: zlib streams from Python's zlib (the reference
implementation) and damaged ones, with tests/data/zlib/cases.txt listing
each case, the status Pictura must give it, and the input (NAME.raw) it
decompresses to.

    python3 -I tools/make_zlib_cases.py tests/data/zlib

Deterministic: the same Python gives the same files.
"""
import os, random, sys, zlib

out = sys.argv[1]
rnd = random.Random(1951)
text = (b"It was the best of times, it was the worst of times, it was the age "
        b"of wisdom, it was the age of foolishness. ") * 40
inputs = {
    "empty": b"",
    "one": b"x",
    "text": text,
    "random": bytes(rnd.randrange(256) for _ in range(20000)),
    "zeros": bytes(70000),               # long matches, distances of 1
    "runs": b"".join(bytes([rnd.randrange(4)]) * rnd.randrange(1, 300) for _ in range(800)),
    "skewed": bytes(min(255, int(rnd.expovariate(0.05))) for _ in range(30000)),
    "big": bytes(rnd.randrange(256) for _ in range(40000)) + text * 10,
}
strategies = {"default": zlib.Z_DEFAULT_STRATEGY, "filtered": zlib.Z_FILTERED,
              "huffman": zlib.Z_HUFFMAN_ONLY, "rle": zlib.Z_RLE, "fixed": zlib.Z_FIXED}
cases = []

def write(name, data, status, raw=None):
    """One case: NAME.zz, and the input it must give back (by name)."""
    with open(f"{out}/{name}.zz", "wb") as f:
        f.write(data)
    cases.append(f"{name} {status} {raw or '-'}")

for iname, raw in inputs.items():
    with open(f"{out}/{iname}.raw", "wb") as f:
        f.write(raw)

for iname, raw in inputs.items():
    for sname, strategy in strategies.items():
        for level in (0, 1, 6, 9):
            if level == 0 and sname != "default":
                continue   # level 0 is stored blocks whatever the strategy
            c = zlib.compressobj(level, zlib.DEFLATED, 15, 9, strategy)
            write(f"{iname}-{sname}-{level}", c.compress(raw) + c.flush(), "ok", iname)
    # small windows (CINFO below 7)
    c = zlib.compressobj(9, zlib.DEFLATED, 9)
    write(f"{iname}-window9", c.compress(raw) + c.flush(), "ok", iname)

# Many small blocks: a flush after every few bytes.
c = zlib.compressobj(6)
parts = [c.compress(text[i:i + 37]) + c.flush(zlib.Z_FULL_FLUSH) for i in range(0, len(text), 37)]
write("text-flushed", b"".join(parts) + c.flush(), "ok", "text")

good = zlib.compress(text, 9)
write("truncated-half", good[: len(good) // 2], "truncated")
write("truncated-adler", good[:-2], "truncated")
write("no-header", good[:1], "truncated")
bad = bytearray(good); bad[-1] ^= 1
write("bad-adler", bytes(bad), "bad_checksum")
bad = bytearray(good); bad[0] = 0x79           # method 9
write("bad-method", bytes(bad), "malformed")
bad = bytearray(good); bad[1] ^= 1             # header check bits
write("bad-fcheck", bytes(bad), "malformed")
write("dictionary", zlib.compressobj(6, zlib.DEFLATED, 15, 9, 0, zdict=b"the age of").compress(text)
      + b"", "unsupported")
write("block-type-3", bytes([0x78, 0x9C, 0x07]) + bytes(8), "malformed")   # BTYPE 11
# a stored block whose NLEN is not the complement of LEN
write("stored-nlen", bytes([0x78, 0x01, 0x01, 0x05, 0x00, 0x00, 0x00]) + b"hello" + bytes(4), "malformed")
# a back-reference before the start: fixed block, length 3 at distance 1 first
# bits: BFINAL=1 BTYPE=01, symbol 257 (7 bits 0000001), distance code 0 (5 bits)
def bits_to_bytes(bits):
    out_, acc, n = bytearray(), 0, 0
    for b in bits:
        acc |= b << n; n += 1
        if n == 8:
            out_.append(acc); acc = n = 0
    if n:
        out_.append(acc)
    return bytes(out_)
huff = lambda code, length: [(code >> (length - 1 - i)) & 1 for i in range(length)]
write("distance-too-far", bytes([0x78, 0x01]) + bits_to_bytes([1, 1, 0] + huff(1, 7) + huff(0, 5) + huff(0, 7))
      + bytes(4), "malformed")
# random damage in the middle: any status but a crash, and no "ok"
for k in range(40):
    bad = bytearray(zlib.compress(inputs["skewed"], 9))
    for _ in range(1 + k % 4):
        i = rnd.randrange(2, len(bad))
        bad[i] ^= 1 << rnd.randrange(8)
    write(f"damaged-{k:02}", bytes(bad), "not_ok")

with open(f"{out}/cases.txt", "w") as f:
    f.write("\n".join(cases) + "\n")
print(len(cases), "cases")
