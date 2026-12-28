--  PNG (ISO/IEC 15948, the W3C PNG specification): every colour type and
--  bit depth, Adam7 interlacing, and transparency from tRNS, decoded to
--  8-bit RGBA. Ancillary chunks other than tRNS are skipped (no gamma or
--  colour-space correction), as most viewers draw PNG.
--
--  Use: Read_Header, then give Decode a Scratch of Scratch_Size bytes and an
--  Image of Image_Size: four bytes (red, green, blue, alpha) for each pixel,
--  rows from the top, each from the left.
package Pictura.PNG with SPARK_Mode is

   --  Pictura's limits: the larger side, and the pixels in all.
   Max_Side   : constant := 2**16;
   Max_Pixels : constant := 2**26;

   type Colour_Type is (Grey, RGB, Indexed, Grey_Alpha, RGBA);

   type Header is record
      Width, Height : Natural := 0;
      Depth         : Natural := 0;   --  bits per sample: 1, 2, 4, 8 or 16
      Colour        : Colour_Type := Grey;
      Interlaced    : Boolean := False;
   end record;

   --  A header Read_Header accepts: within the limits and a combination
   --  of depth and colour type PNG allows.
   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height) <= Max_Pixels
      and then (case H.Colour is
                   when Grey                     => H.Depth in 1 | 2 | 4 | 8 | 16,
                   when Indexed                  => H.Depth in 1 | 2 | 4 | 8,
                   when RGB | Grey_Alpha | RGBA  => H.Depth in 8 | 16));

   --  The signature and the IHDR chunk, with its CRC.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then Data'Length >= 33);

   --  The bytes the decompressed, still filtered, image takes.
   function Scratch_Size (H : Header) return Natural
   with Pre  => Valid (H),
        Post => Scratch_Size'Result in 1 .. 9 * Max_Pixels;

   function Image_Size (H : Header) return Natural is
     (Natural (4 * Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height)))
   with Pre => Valid (H);

   --  The whole file. Result is Too_Small when Scratch or Image is smaller
   --  than the header asks for; then nothing is written.
   procedure Decode
     (Data    : Byte_Array;
      Scratch : in out Byte_Array;
      Image   : in out Byte_Array;
      H       : out Header;
      Result  : out Status)
   with Pre  => Data'Last <= Max_Input
                and then Scratch'Last < Natural'Last and then Image'Last < Natural'Last,
        Post => (if Result = Ok then Valid (H));

end Pictura.PNG;
