--  TIFF 6.0, and BigTIFF: the images archives keep. One page at a time,
--  and one region of it at a time, so an image of any size is read in
--  memory bounded by the region and one strip or tile.
--
--  Read: strips and tiles, either byte order, contiguous or separate
--  planes; uncompressed, LZW, Deflate and PackBits, with the horizontal
--  predictor; grey (BlackIsZero or WhiteIsZero) at 1, 2, 4, 8 or 16 bits,
--  palettes at 1, 2, 4 or 8, RGB at 8 or 16, with alpha (associated or
--  not); fill order either way; several pages.
--  Unsupported: CCITT fax, JPEG, zstd and other compressions; CMYK, YCbCr
--  and Lab; floating-point and signed samples.
--
--  Out: RGBA, 8 bits a sample (four bytes a pixel) or 16 (eight bytes, each
--  sample high byte first). From 16 bits to 8 the high byte is kept; from
--  fewer, samples are scaled exactly. Associated alpha is undone at the
--  output depth. The Orientation tag is reported, not applied.
--
--  The file is read through Read_At, so it need not be in memory: a
--  source reads Into'Length bytes at Offset (fewer at the end of the file).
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
   Max_Pages  : constant := 65_536;

   type Photometric_Kind is (White_Is_Zero, Black_Is_Zero, RGB, Palette);
   type Compression_Kind is (None, LZW, Deflate, PackBits);
   type Alpha_Kind is (No_Alpha, Associated, Unassociated);

   subtype File_Offset is Long_Long_Integer range 0 .. 2**62;

   type Page is record
      Width, Height  : Natural := 0;
      Bits           : Natural := 0;    --  a sample: 1, 2, 4, 8 or 16
      Samples        : Natural := 0;    --  a pixel, alpha and extras included
      Photometric    : Photometric_Kind := Black_Is_Zero;
      Compression    : Compression_Kind := None;
      Planar         : Boolean := False;   --  one plane for each sample
      Predictor      : Boolean := False;   --  horizontal differencing
      Fill_Reversed  : Boolean := False;   --  FillOrder 2: bits low first
      Alpha          : Alpha_Kind := No_Alpha;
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
   end record;

   --  The bytes of one row of one block (of one plane, when separate).
   function Block_Row_Bytes (P : Page) return Long_Long_Integer is
     ((Long_Long_Integer (P.Block_Width) * Long_Long_Integer (P.Bits)
       * Long_Long_Integer (if P.Planar then 1 else P.Samples) + 7) / 8)
   with Pre  => P.Block_Width <= Max_Side and then P.Bits <= 16 and then P.Samples <= 8,
        Post => Block_Row_Bytes'Result in 0 .. 2**28;

   function Valid (P : Page) return Boolean is
     (P.Width in 1 .. Max_Side and then P.Height in 1 .. Max_Side
      and then P.Bits in 1 | 2 | 4 | 8 | 16 and then P.Samples in 1 .. 8
      and then P.Block_Width in 1 .. Max_Side and then P.Block_Height in 1 .. Max_Side
      and then P.Blocks_Across in 1 .. Max_Side and then P.Blocks_Down in 1 .. Max_Side
      and then P.Offsets_Size in 2 | 4 | 8 and then P.Counts_Size in 2 | 4 | 8
      and then (if P.Photometric = RGB then P.Samples >= 3 and then P.Bits >= 8)
      and then (if P.Photometric = Palette then P.Samples = 1 and then P.Bits <= 8)
      and then (if P.Predictor then P.Bits >= 8)
      and then Block_Row_Bytes (P) * Long_Long_Integer (P.Block_Height) <= Max_Block);

   --  Page Number (0 for the first) of the file.
   procedure Read_Page (S : in out Source; Number : Natural; P : out Page; Result : out Status)
   with Post => (if Result = Ok then Valid (P));

   --  The pages in the file (up to Max_Pages).
   procedure Count_Pages (S : in out Source; Count : out Natural; Result : out Status);

   type Depth is (Eight, Sixteen);

   function Pixel_Bytes (D : Depth) return Positive is (if D = Eight then 4 else 8);

   --  The buffers Decode_Region needs for the region (X, Y, W, H): the
   --  largest compressed strip or tile it reads, and one unpacked block.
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

end Pictura.TIFF;
