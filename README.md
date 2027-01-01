# Pictura

Pictura ("painting") decodes PNG, JPEG, TIFF, GIF and WebP images in Ada,
written in SPARK so that it can be proved free of run-time errors. It is
part of Encephalon Systems, beside Libellus and Tabula.

An image decoder reads files from anywhere, and image libraries are among
the most attacked code there is. Pictura is built for that:

- **No heap.** The caller gives every buffer, sized from the header before
  anything is decoded; the library never allocates.
- **Refused, not read past.** A damaged or hostile file gives a status
  (`Truncated`, `Malformed`, `Bad_Checksum`, `Unsupported`, `Too_Large`),
  never an exception, a read outside its buffer or an overflow.
- **Proved.** gnatprove shows every array index in range, every integer
  in range and every loop ending, for any input the preconditions allow.
  Whether the pixels are the *right* pixels is what the tests check, against
  reference decoders, byte for byte.

## What it reads

| Package | Reads | Output |
|---|---|---|
| `Pictura.PNG` | Every PNG of the standard: greyscale, RGB, palette, with alpha, 1 to 16 bits, interlaced (Adam7); CRCs checked; `tRNS` transparency. Animated PNG (APNG) frame by frame: each disposal (none, background, previous) and blending (source, over), the default image in the animation or apart from it, sequence numbers checked | RGBA, 8 bits |
| `Pictura.JPEG` | Baseline, extended and progressive JPEG, 8 or 12-bit samples, 1, 3 or 4 components (grey, YCbCr, RGB, CMYK, YCCK), any sampling, restart markers, Huffman or arithmetic coding, JFIF and Adobe colour | RGBA, 8 bits, identical to libjpeg-turbo's default decoder |
| `Pictura.TIFF` | TIFF 6.0 and BigTIFF, either byte order, strips and tiles, contiguous or separate planes; uncompressed, LZW, Deflate and PackBits, with the horizontal and floating-point predictors; CCITT fax (Modified Huffman, Group 3 one- and two-dimensional, Group 4); JPEG (each strip or tile after the shared JPEGTables); grey (either polarity) 1 to 16 bits, palettes, RGB, CMYK, YCbCr (any subsampling libtiff reads) and CIE or ICC L\*a\*b\*; unsigned, signed and floating-point samples up to 64 bits; alpha associated or not; several pages | RGBA, 8 or 16 bits, of any region |
| `Pictura.GIF` | GIF87a and GIF89a: the first image, on the logical screen (grown to hold it), as a browser draws a GIF before it animates; or every frame of the animation in turn, with its delay, its disposal (keep, clear, restore) and the loop count; global and local colour tables, interlacing, the transparent colour | RGBA, 8 bits |
| `Pictura.WebP` | Lossless WebP (VP8L): every transform (predictor, colour, subtract green, colour indexing with bundled pixels), the colour cache, groups of prefix codes. Lossy WebP (VP8, its key frame): segments, token partitions, every intra mode, the simple and normal loop filters, and its alpha plane (ALPH, raw or lossless, with each of its filters). In the simple container or the extended one (VP8X), its metadata chunks skipped. Animated WebP frame by frame, lossless and lossy frames mixed, blended or not, disposed of or not | RGBA, 8 bits, identical to libwebp's (for lossy, its upsampling of U and V and its conversion to RGB; for an animation, its animation decoder's frames) |
| `Pictura.Inflate` | DEFLATE in a zlib wrapper, or in PNG's IDAT chunks | bytes |
| `Pictura.LZW` | TIFF's LZW, and PackBits | bytes |
| `Pictura.Fax` | CCITT T.4 and T.6 fax, as TIFF holds it | bits, a row a byte-aligned run |
| `Pictura.Checksums` | CRC-32 and Adler-32 | |

TIFF is read through a generic byte source (`Read_At`), not a buffer
holding the file: an archive's master image of any size is decoded a
region at a time, in memory bounded by the region and one strip or tile.
The Orientation tag is reported, not applied.

YCbCr, L\*a\*b\* and CMYK are made RGB as libtiff's RGBA reader makes
them, to the byte (its fixed-point YCbCr tables, its single-precision
L\*a\*b\* arithmetic in its order, its CMYK rule); JPEG strips are libjpeg's
pixels, as libtiff gives them.

Not read yet: old-style JPEG in TIFF (compression 6), fax's uncompressed
mode, zstd, LogLuv and ITU L\*a\*b\* TIFF; lossless and hierarchical JPEG.
Each is refused with `Unsupported`.

Animations are drawn alike: `Start`, then `Next_Frame` until `Done`, each
call leaving the frame on a canvas of the image's size, which starts
transparent. A still file plays as one frame. Blending "over" is the integer
arithmetic of libwebp and Chromium, neither premultiplied; for an APNG, over
a transparent pixel the frame's own pixel is kept (the exact result), where
libwebp, for its own format, blends there too, and Pictura does as libwebp
does. `Decode` draws a WebP animation's first frame, and an APNG's default
image, as a viewer that does not animate them shows them.

## Use

```ada
Pictura.PNG.Read_Header (Data, H, Result);                 --  the size, from the header
--  allocate Scratch (Scratch_Size (H)) and Image (Image_Size (H)) bytes
Pictura.PNG.Decode (Data, Scratch, Image, H, Result);

package Disk_TIFF is new Pictura.TIFF (Disk, Read_At);      --  your byte source
Disk_TIFF.Read_Page (S, 0, Page, Result);
Disk_TIFF.Buffer_Sizes (S, Page, X, Y, W, H, Compressed, Coefficients, Block, Result);
Disk_TIFF.Decode_Region (S, Page, X, Y, W, H, Disk_TIFF.Sixteen, Compressed_Buf, Coefficient_Buf, Block_Buf,
                         Image, Result);
--  (the forms without Coefficients read every page but a JPEG one, which they refuse)

Pictura.GIF.Start (Data, H, A, Canvas, Saved, Result);      --  Canvas and Saved: Image_Size (H) bytes each
loop
   Pictura.GIF.Next_Frame (Data, H, A, Canvas, Saved, F, Done, Result);
   exit when Done or else Result /= Ok;
   --  show Canvas for F.Delay_Time hundredths of a second; A.Loops says how often to play it all
end loop;

Pictura.WebP.Read_Header (Data, H, Result);
--  allocate Image (Image_Size (H)) bytes, Pixels (Pixels_Size (H)) and Codes (Codes_Size) entries
--  (lossless or lossy alike: H.Lossy says which it is)
Pictura.WebP.Decode (Data, H, Image, Pixels, Codes, Result);

Pictura.WebP.Start (H, A, Canvas, Result);                  --  Canvas and Scratch: Image_Size (H) bytes each
Pictura.WebP.Next_Frame (Data, H, A, Canvas, Scratch, Pixels, Codes, F, Done, Result);
--  F.Duration milliseconds; A.Loops times, 0 for ever

Pictura.PNG.Start (Data, H, A, Canvas, Result);            --  Canvas, Saved, Own: Image_Size (H) bytes each
Pictura.PNG.Next_Frame (Data, H, A, Canvas, Saved, Own, Scratch, F, Done, Result);
--  F.Delay_Num / F.Delay_Den seconds
```

`examples/view_png.adb` is a viewer built on Tabula that uses all three
(`view_png FILE...`; Left and Right to move between pictures).

## Building and testing

```sh
gprbuild -P tests/pictura_tests.gpr -XPICTURA_CONTRACTS=on
bin/tests-contracts-on/test_pictura          # from this folder
gnatprove -P pictura.gpr --level=2           # the proofs
gnatprove -P prove/prove.gpr -u proof_tiff.ads --level=2   # TIFF, through an instance
```

The tests (in `tests/data`, each set made by a script in `tools/`):

- **zlib:** 187 streams, every block type and edge case, against Python's
  zlib.
- **PNG:** all of PngSuite (176 images, 14 of which must be refused),
  against pypng; each also played as an animation of one frame.
- **APNG:** 90 animations written chunk by chunk (every colour type and
  depth, palettes and keys, interlacing, every filter, the default image in
  the animation or apart from it, data split over chunks, each disposal and
  blending), each frame's pixels from pypng and the frames put together by
  the specification, with Pillow and FFmpeg agreeing where they can (they
  differ from the specification in places, listed in
  `tools/make_apng_cases.py`); and 9 that must be refused (a sequence
  number out of order, a frame outside the canvas, damaged or short frame
  data, a frame with no data).
- **JPEG:** 65 files from cjpeg (baseline, progressive, every sampling,
  restart intervals, greyscale, optimised and arithmetic tables), and 69
  more (CMYK and YCCK, arithmetic-coded, 12-bit samples),
  compared with djpeg's output by CRC.
- **TIFF:** 536 files of known pixels in every layout, compression, byte
  order and depth libtiff's tiffcp writes, each checked whole and as a
  region at 8 and 16 bits: CMYK, signed, wide and floating-point samples,
  fax (Group 3 and 4 in each of tiffcp's options, strips and tiles, either
  fill order, and Modified Huffman from Pillow's libtiff, at 67 and at 2,700
  pixels across, where the extended make-up codes come in), and YCbCr,
  L\*a\*b\* and JPEG against libtiff's own RGBA reader (tiff2rgba), no other
  reader agreeing with it to the byte; and the formats that must be refused.
- **GIF:** 90 files written by Pillow, ImageMagick and by hand (every
  palette size, interlacing, transparency, offsets, a screen of 0 by 0, an
  LZW table that fills with no Clear), against Pillow; and 7 that must be
  refused.
- **GIF animation:** 40 animations written by Pillow, ImageMagick and by
  hand (every disposal, frames cropped to what changed, local colour
  tables, interlacing, a frame past the screen, Restore first, no
  trailer), every frame against ImageMagick's `-coalesce`, with Pillow
  agreeing (but where it keeps a frame's disposal method for the next
  frame that gives none); and each still GIF's first frame as `Decode`
  draws it.
- **WebP:** 91 lossless files written by libwebp 1.6.0 through Pillow
  (sizes from 1 by 1, every method 0 to 6 and quality, 2 to 256 colours,
  alpha exact or not, grey, the extended container with ICC and EXIF),
  against libwebp's own decoding, an animation's first frame among them; and
  7 that must be refused (a damaged container or header).
- **Lossy WebP:** 101 files encoded by libwebp 1.6.0 with every option
  VP8 has (sizes from 1 by 1, every quality and method, the loop filter
  off, simple and normal at each strength and sharpness and at levels 15
  and 40 where its edge test changes, one to four segments, one to eight
  token partitions, alpha raw and compressed under each of its filters),
  against libwebp's own decoding through Pillow; and 12 that must be
  refused (a damaged frame header, a frame that is not a key frame,
  partitions past the chunk, damaged alpha). Made by
  `tools/make_webp_lossy_cases.py`.
- **WebP animation:** 80 animations put together chunk by chunk from
  lossless and lossy frames (anywhere on the canvas, blended or not,
  disposed of or not, libwebp's key frames, chunks to pass over, an ANMF
  whose size disagrees with its bitstream's) and 6 written by libwebp's own
  animation encoder, every frame against libwebp's animation decoder
  through Pillow; and 6 that must be refused. Every still WebP also plays
  as one frame.
- **Hostile files:** every case above damaged at random, thousands of
  times: never an exception.

`PICTURA_CONTRACTS=on` also checks the contracts while the tests run.

## Status

Proved with GNATprove (`--level=2`), free of run-time errors (no
overflow, no index out of range, no uninitialised read) and meeting every
stated contract:

<table>
<tr><th>Unit</th><th>Checks</th><th>Open</th></tr>
<tr><td>PNG and APNG (with zlib and checksums)</td><td>970</td><td>0</td></tr>
<tr><td>LZW and PackBits</td><td>105</td><td>0</td></tr>
<tr><td>TIFF (through <code>prove/</code>'s instance), with JPEG in TIFF</td><td>922</td><td>0</td></tr>
<tr><td>Fax (CCITT T.4 and T.6)</td><td>218</td><td>0</td></tr>
<tr><td>CIE L*a*b* to sRGB (with its gamma step)</td><td>118</td><td>0</td></tr>
<tr><td>JPEG</td><td>931</td><td>0</td></tr>
<tr><td>GIF (with its animation)</td><td>402</td><td>0</td></tr>
<tr><td>WebP (lossless, and the animation)</td><td>1,101</td><td>0</td></tr>
<tr><td>WebP (lossy, VP8)</td><td>916</td><td>0</td></tr>
<tr><td>Blending (an animation's frames drawn "over")</td><td>33</td><td>0</td></tr>
</table>

Every decoder is proved: 5,716 checks, none open. A unit's checks are
the prover's and flow analysis's, each counted once
(<code>obj/gnatprove/*.spark</code>).

Where a bound follows from the image's own sizes but would be costly to
prove, the code checks it anyway and refuses or skips what fails (most
such checks are marked "cannot be"): a guard on a case the sizes already
rule out, kept so the proof need not follow the arithmetic.

## Licence

MIT; see `LICENSE`. PngSuite is Willem van Schaik's, under its own terms
(`tests/data/pngsuite/LICENSE`).
