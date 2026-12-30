--  VP8 (RFC 6386): the one key frame a lossy WebP holds. It is decoded to
--  Y, U and V planes in Work, the loop filter is run over them, and they
--  are written to Image's red, green and blue bytes as libwebp writes them:
--  U and V brought up to full size by its "fancy" upsampling (each sample
--  a 9-3-3-1 blend of the four nearest), then its fixed-point conversion
--  to RGB. Image's alpha bytes are not touched.
private package Pictura.WebP.Lossy with SPARK_Mode is

   --  Y, U and V for every macroblock (16 x 16 + 2 x 8 x 8), and a word
   --  of filter settings each.
   function Work_Size (Width, Height : Positive) return Natural is
     (385 * ((Width + 15) / 16) * ((Height + 15) / 16))
   with Pre => Width <= Max_Side and then Height <= Max_Side;

   --  Data (First .. Last) is the VP8 chunk's payload, whose frame header
   --  Read_Header has already checked. Too_Small when Image or Work is
   --  smaller than it must be.
   procedure Decode
     (Data          : Byte_Array;
      First, Last   : Natural;
      Width, Height : Positive;
      Image         : in out Byte_Array;
      Work          : in out Pixel_Array;
      Result        : out Status)
   with Pre => Data'Last <= Max_Input and then First >= Data'First and then Last <= Data'Last
               and then First <= Last and then Width <= Max_Side and then Height <= Max_Side
               and then Image'Last < Natural'Last and then Work'Last < Natural'Last;

end Pictura.WebP.Lossy;
