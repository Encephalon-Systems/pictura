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
| `Pictura.PNG` | Every PNG of the standard: greyscale, RGB, palette, with alpha, 1 to 16 bits, interlaced (Adam7); CRCs checked; `tRNS` transparency | RGBA, 8 bits |
| `Pictura.JPEG` | Baseline and progressive JPEG, 1 or 3 components, any sampling, restart markers, JFIF and Adobe colour | RGBA, 8 bits, identical to libjpeg-turbo's default decoder |
| `Pictura.TIFF` | TIFF 6.0 and BigTIFF, either byte order, strips and tiles, contiguous or separate planes; uncompressed, LZW, Deflate and PackBits, with the horizontal predictor; grey (either polarity) 1 to 16 bits, palettes, RGB 8 and 16 bits, alpha associated or not; several pages | RGBA, 8 or 16 bits, of any region |
| `Pictura.GIF` | GIF87a and GIF89a: the first image, on the logical screen (grown to hold it), as a browser draws a GIF before it animates; or every frame of the animation in turn, with its delay, its disposal (keep, clear, restore) and the loop count; global and local colour tables, interlacing, the transparent colour | RGBA, 8 bits |
| `Pictura.WebP` | Lossless WebP (VP8L): every transform (predictor, colour, subtract green, colour indexing with bundled pixels), the colour cache, groups of prefix codes; in the simple container or the extended one (VP8X), its metadata chunks skipped | RGBA, 8 bits, identical to libwebp's |
| `Pictura.Inflate` | DEFLATE in a zlib wrapper, or in PNG's IDAT chunks | bytes |
| `Pictura.LZW` | TIFF's LZW, and PackBits | bytes |
| `Pictura.Checksums` | CRC-32 and Adler-32 | |

TIFF is read through a generic byte source (`Read_At`), not a buffer
holding the file: an archive's master image of any size is decoded a
region at a time, in memory bounded by the region and one strip or tile.
The Orientation tag is reported, not applied.

Not read yet: CCITT fax (Group 3 and 4) and JPEG inside TIFF, CMYK, YCbCr
and Lab TIFF, floating-point samples; arithmetic-coded and 12-bit JPEG;
APNG; lossy and animated WebP. Each is refused with `Unsupported`.

## Use

```ada
Pictura.PNG.Read_Header (Data, H, Result);                 --  the size, from the header
--  allocate Scratch (Scratch_Size (H)) and Image (Image_Size (H)) bytes
Pictura.PNG.Decode (Data, Scratch, Image, H, Result);

package Disk_TIFF is new Pictura.TIFF (Disk, Read_At);      --  your byte source
Disk_TIFF.Read_Page (S, 0, Page, Result);
Disk_TIFF.Buffer_Sizes (S, Page, X, Y, W, H, Compressed, Block, Result);
Disk_TIFF.Decode_Region (S, Page, X, Y, W, H, Disk_TIFF.Sixteen, Compressed_Buf, Block_Buf, Image, Result);

Pictura.GIF.Start (Data, H, A, Canvas, Saved, Result);      --  Canvas and Saved: Image_Size (H) bytes each
loop
   Pictura.GIF.Next_Frame (Data, H, A, Canvas, Saved, F, Done, Result);
   exit when Done or else Result /= Ok;
   --  show Canvas for F.Delay_Time hundredths of a second; A.Loops says how often to play it all
end loop;

Pictura.WebP.Read_Header (Data, H, Result);
--  allocate Image (Image_Size (H)) bytes, Pixels (Pixels_Size (H)) and Codes (Codes_Size) entries
Pictura.WebP.Decode (Data, H, Image, Pixels, Codes, Result);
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
  against pypng.
- **JPEG:** 65 files from cjpeg (baseline, progressive, every sampling,
  restart intervals, greyscale, optimised and arithmetic tables), compared
  with djpeg's output by CRC.
- **TIFF:** 233 files of known pixels in every layout, compression, byte
  order and depth libtiff's tiffcp writes, each checked whole and as a
  region at 8 and 16 bits; and the formats that must be refused.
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
- **WebP:** 99 lossless files written by libwebp 1.6.0 through Pillow
  (sizes from 1 by 1, every method 0 to 6 and quality, 2 to 256 colours,
  alpha exact or not, grey, the extended container with ICC and EXIF),
  against libwebp's own decoding; and 9 that must be refused (lossy, an
  animation, a damaged container or header).
- **Hostile files:** every case above damaged at random, thousands of
  times: never an exception.

`PICTURA_CONTRACTS=on` also checks the contracts while the tests run.

## Status

Proved with GNATprove (`--level=2`), free of run-time errors (no
overflow, no index out of range, no uninitialised read) and meeting every
stated contract:

<table>
<tr><th>Unit</th><th>Checks</th><th>Open</th></tr>
<tr><td>PNG (with zlib and checksums)</td><td>685</td><td>0</td></tr>
<tr><td>LZW and PackBits</td><td>105</td><td>0</td></tr>
<tr><td>TIFF (through <code>prove/</code>'s instance)</td><td>580</td><td>0</td></tr>
<tr><td>JPEG</td><td>931</td><td>0</td></tr>
<tr><td>GIF (with its animation)</td><td>402</td><td>0</td></tr>
<tr><td>WebP (lossless)</td><td>685</td><td>0</td></tr>
</table>

Every decoder is proved: 3,388 checks, none open.

Where a bound follows from the image's own sizes but would be costly to
prove, the code checks it anyway and refuses or skips what fails (most
such checks are marked "cannot be"): a guard on a case the sizes already
rule out, kept so the proof need not follow the arithmetic.

## Licence

MIT; see `LICENSE`. PngSuite is Willem van Schaik's, under its own terms
(`tests/data/pngsuite/LICENSE`).
