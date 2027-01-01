--  TIFF 6.0, and BigTIFF: the images archives keep. One page at a time,
--  and one region of it at a time, so an image of any size is read in
--  memory bounded by the region and one strip or tile.
--
--  Read: strips and tiles, either byte order, contiguous or separate
--  planes; uncompressed, LZW, Deflate and PackBits, with the horizontal
--  predictor or (for floating-point samples) the floating-point one; grey
--  (BlackIsZero or WhiteIsZero) at 1, 2, 4, 8, 16, 32 or 64 bits, palettes
--  at 1, 2, 4 or 8, RGB and CMYK at 8 bits or more, with alpha (associated
--  or not; for CMYK, not); unsigned, signed and floating-point samples
--  (16, 24, 32 or 64 bits); YCbCr at 8 bits, subsampled as libtiff reads
--  it (1, 2 or 4 across by 1, 2 or 4 down, never more down than across but
--  for 1 by 2); CIE L*a*b* and ICC L*a*b* at 8 or 16 bits; fill order
--  either way; several pages.
--  Unsupported: CCITT fax, JPEG, zstd and other compressions; ITU L*a*b*;
--  inks other than CMYK; alpha beside YCbCr or L*a*b*.
--
--  Out: RGBA, 8 bits a sample (four bytes a pixel) or 16 (eight bytes, each
--  sample high byte first). From 16 bits to 8 the high byte is kept; from
--  fewer, samples are scaled exactly. A sample of 32 or 64 bits is first
--  cut to its high 16; a signed one is first moved up by half its range
--  (the least becomes 0); a floating-point one becomes the 16-bit
--  round (v * 65535) of v held to 0 .. 1 (NaN as 0), rounding a half up.
--  CMYK becomes RGB as libtiff's RGBA reader makes it, at the output depth:
--  R = (Max - K) * (Max - C) / Max, rounded down, and so for G and B.
--  YCbCr and L*a*b* become RGB as that reader makes them, at 8 bits (times
--  257 for 16): YCbCr through its tables, from YCbCrCoefficients and
--  ReferenceBlackWhite, each Cb and Cr given to every pixel of its block;
--  L*a*b* through XYZ to its sRGB display, under the WhitePoint (D50 when
--  there is none); ICC L*a*b* as CIE L*a*b* with a* and b* moved down by
--  half their range.
--  Associated alpha is undone at the output depth. The Orientation tag is
--  reported, not applied.
--
--  The file is read through Read_At, so it need not be in memory: a
--  source reads Into'Length bytes at Offset (fewer at the end of the file).
with Pictura.JPEG;

generic
   type Source (<>) is limited private;
   with procedure Read_At
     (S      : in out Source;
      Offset : Long_Long_Integer;
      Into   : out Byte_Array;
      Got    : out Natural)
   with Post => Got <= Into'Length;
package Pictura.TIFF with SPARK_Mode is

   Max_Side   : constant := 2**24;      --  a side, in pixels
   Max_Region : constant := 2**26;      --  pixels in one region
   Max_Block  : constant := 2**28;      --  bytes in one strip or tile, unpacked
   Max_Tables : constant := 2**16;      --  bytes of JPEGTables
   Max_Pages  : constant := 65_536;

   type Photometric_Kind is (White_Is_Zero, Black_Is_Zero, RGB, Palette, CMYK, YCbCr, CIELab, ICCLab);
   type Format_Kind is (Unsigned_Integer, Signed_Integer, Floating_Point);
   type Predictor_Kind is (No_Predictor, Horizontal, Floating);
   type Compression_Kind is (None, LZW, Deflate, PackBits, Fax_RLE, Fax_G3, Fax_G4, JPEG);
   type Alpha_Kind is (No_Alpha, Associated, Unassociated);

   subtype File_Offset is Long_Long_Integer range 0 .. 2**62;

   --  A RATIONAL tag's value, as libtiff reads it: (float) N / (float) D,
   --  or 0 when D is 0.
   subtype Rational is Float range 0.0 .. 4.3E9;
   type Rationals is array (Natural range <>) of Rational;

   type Page is record
      Width, Height  : Natural := 0;
      Bits           : Natural := 0;    --  a sample: 1, 2, 4, 8, 16, 24, 32 or 64
      Samples        : Natural := 0;    --  a pixel, alpha and extras included
      Format         : Format_Kind := Unsigned_Integer;
      Photometric    : Photometric_Kind := Black_Is_Zero;
      Compression    : Compression_Kind := None;
      Planar         : Boolean := False;   --  one plane for each sample
      Predictor      : Predictor_Kind := No_Predictor;
      Fill_Reversed  : Boolean := False;   --  FillOrder 2: bits low first
      Fax_2D         : Boolean := False;   --  Group 3: T4Options bit 0, rows may be 2D
      Alpha          : Alpha_Kind := No_Alpha;
      --  YCbCr: the subsampling, across and down (1, 2 or 4), and the
      --  conversion's constants. L*a*b*: the white point.
      Sub_Across     : Positive := 1;
      Sub_Down       : Positive := 1;
      Luma           : Rationals (0 .. 2) := [0.299, 0.587, 0.114];
      Reference      : Rationals (0 .. 5) := [0.0, 255.0, 128.0, 255.0, 128.0, 255.0];
      White_Point    : Rationals (0 .. 1) := [0.345741928, 0.358560443];   --  D50, as libtiff gives it
      Orientation    : Natural := 1;       --  as the tag says, 1 to 8
      Block_Width    : Natural := 0;       --  a strip is a block the image's width
      Block_Height   : Natural := 0;
      Blocks_Across  : Natural := 0;
      Blocks_Down    : Natural := 0;
      --  Where things are in the file.
      Little_Endian  : Boolean := True;
      Offsets_At     : File_Offset := 0;
      Offsets_Size   : Natural := 4;       --  2, 4 or 8 bytes an entry
      Counts_At      : File_Offset := 0;
      Counts_Size    : Natural := 4;
      Colour_Map_At  : File_Offset := 0;
      --  JPEG: the shared tables (JPEGTables), an abbreviated stream that
      --  each strip or tile's own is read after; length 0 when there are none.
      Tables_At      : File_Offset := 0;
      Tables_Length  : Natural range 0 .. Max_Tables := 0;
   end record;

   function Subsampled (P : Page) return Boolean is
     (P.Photometric = YCbCr and then (P.Sub_Across > 1 or else P.Sub_Down > 1));

   --  The image rows one group of a block holds: Sub_Down for subsampled
   --  YCbCr, whose units are that many rows high; 1 for every other.
   function Group_Rows (P : Page) return Positive is (if Subsampled (P) then P.Sub_Down else 1)
   with Pre => P.Sub_Down <= 4, Post => Group_Rows'Result <= 4;

   --  The bytes of one group of one block (of one plane, when separate):
   --  a row, or for subsampled YCbCr a row of units, each Sub_Across by
   --  Sub_Down Y samples and then a Cb and a Cr.
   function Block_Row_Bytes (P : Page) return Long_Long_Integer is
     (if Subsampled (P)
      then (Long_Long_Integer (P.Block_Width) + Long_Long_Integer (P.Sub_Across) - 1)
           / Long_Long_Integer (P.Sub_Across) * Long_Long_Integer (P.Sub_Across * P.Sub_Down + 2)
      else (Long_Long_Integer (P.Block_Width) * Long_Long_Integer (P.Bits)
            * Long_Long_Integer (if P.Planar then 1 else P.Samples) + 7) / 8)
   with Pre  => P.Block_Width <= Max_Side and then P.Bits <= 64 and then P.Samples <= 8
                and then P.Sub_Across <= 4 and then P.Sub_Down <= 4,
        Post => Block_Row_Bytes'Result in 0 .. 2**30;

   --  The groups of a whole block.
   function Block_Groups (P : Page) return Long_Long_Integer is
     ((Long_Long_Integer (P.Block_Height) + Long_Long_Integer (Group_Rows (P)) - 1)
      / Long_Long_Integer (Group_Rows (P)))
   with Pre  => P.Block_Height <= Max_Side and then P.Sub_Down <= 4,
        Post => Block_Groups'Result in 0 .. Max_Side;

   function Valid (P : Page) return Boolean is
     (P.Width in 1 .. Max_Side and then P.Height in 1 .. Max_Side
      and then P.Bits in 1 | 2 | 4 | 8 | 16 | 24 | 32 | 64 and then P.Samples in 1 .. 8
      and then (if P.Format = Floating_Point then P.Bits in 16 | 24 | 32 | 64 else P.Bits /= 24)
      and then P.Block_Width in 1 .. Max_Side and then P.Block_Height in 1 .. Max_Side
      and then P.Blocks_Across in 1 .. Max_Side and then P.Blocks_Down in 1 .. Max_Side
      and then P.Offsets_Size in 2 | 4 | 8 and then P.Counts_Size in 2 | 4 | 8
      and then P.Sub_Across in 1 | 2 | 4 and then P.Sub_Down in 1 | 2 | 4
      and then (if P.Photometric not in YCbCr then P.Sub_Across = 1 and then P.Sub_Down = 1)
      and then (if P.Photometric in YCbCr | CIELab | ICCLab
                then P.Samples = 3 and then P.Format /= Floating_Point and then P.Alpha = No_Alpha)
      and then (if P.Photometric = YCbCr then P.Bits = 8)
      and then (if Subsampled (P) then not P.Planar and then P.Predictor = No_Predictor)
      and then (if P.Photometric in CIELab | ICCLab then P.Bits in 8 | 16 and then not P.Planar)
      and then P.Luma (1) >= 1.0E-10
      and then (if P.Photometric = YCbCr then (for all I in 0 .. 5 => P.Reference (I) < 2_147_483_648.0))
      and then (if P.Photometric in CIELab | ICCLab
                then P.White_Point (0) in 0.001 .. 1.0 and then P.White_Point (1) in 0.001 .. 1.0)
      and then (if P.Photometric = RGB then P.Samples >= 3 and then P.Bits >= 8)
      and then (if P.Photometric = CMYK then P.Samples >= 4 and then P.Bits >= 8 and then P.Alpha /= Associated)
      and then (if P.Photometric = Palette
                then P.Samples = 1 and then P.Bits <= 8 and then P.Format = Unsigned_Integer)
      and then (if P.Predictor = Horizontal then P.Bits in 8 | 16 | 32 | 64)
      and then (if P.Predictor = Floating then P.Format = Floating_Point)
      and then Block_Row_Bytes (P) * Block_Groups (P) <= Max_Block
      and then (if P.Compression = JPEG
                then P.Bits = 8 and then not P.Planar and then P.Alpha = No_Alpha
                     and then ((P.Samples = 1 and then P.Photometric = Black_Is_Zero)
                               or else (P.Samples = 3 and then P.Photometric in RGB | YCbCr))
                     and then P.Block_Width <= 65_535 and then P.Block_Height <= 65_535
                     and then Long_Long_Integer (P.Block_Width) * Long_Long_Integer (P.Block_Height) <= 2**24));

   --  Page Number (0 for the first) of the file.
   procedure Read_Page (S : in out Source; Number : Natural; P : out Page; Result : out Status)
   with Post => (if Result = Ok then Valid (P));

   --  The pages in the file (up to Max_Pages).
   procedure Count_Pages (S : in out Source; Count : out Natural; Result : out Status);

   type Depth is (Eight, Sixteen);

   function Pixel_Bytes (D : Depth) return Positive is (if D = Eight then 4 else 8);

   --  The buffers Decode_Region needs for the region (X, Y, W, H): the
   --  largest compressed strip or tile it reads, and one unpacked block
   --  (and a row more, for the floating-point predictor).
   procedure Buffer_Sizes
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      Compressed : out Natural;
      Block      : out Natural;
      Result     : out Status)
   with Pre => Valid (P);

   --  The pixels of the region (X, Y, W, H) into Image, rows from the top:
   --  W * H * Pixel_Bytes (D) bytes from Image'First.
   procedure Decode_Region
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      D          : Depth;
      Compressed : in out Byte_Array;
      Block      : in out Byte_Array;
      Image      : in out Byte_Array;
      Result     : out Status)
   with Pre => Valid (P) and then Compressed'Last < Natural'Last and then Block'Last < Natural'Last
               and then Image'Last < Natural'Last;

   --  JPEG (compression 7) needs a buffer of coefficients as well, and
   --  these two give it; the two above refuse a JPEG page as Unsupported,
   --  and these read every other page as those do.
   procedure Buffer_Sizes
     (S            : in out Source;
      P            : Page;
      X, Y, W, H   : Natural;
      Compressed   : out Natural;
      Coefficients : out Natural;
      Block        : out Natural;
      Result       : out Status)
   with Pre => Valid (P);

   procedure Decode_Region
     (S            : in out Source;
      P            : Page;
      X, Y, W, H   : Natural;
      D            : Depth;
      Compressed   : in out Byte_Array;
      Coefficients : in out Pictura.JPEG.Coefficient_Array;
      Block        : in out Byte_Array;
      Image        : in out Byte_Array;
      Result       : out Status)
   with Pre => Valid (P) and then Compressed'Last < Natural'Last and then Block'Last < Natural'Last
               and then Image'Last < Natural'Last and then Coefficients'Last < Natural'Last;

end Pictura.TIFF;
