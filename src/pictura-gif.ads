--  GIF (GIF87a and GIF89a, the CompuServe specification of 1990): the first
--  image, decoded to 8-bit RGBA on the logical screen, as a browser draws a
--  GIF before its animation starts. Global and local colour tables,
--  interlacing, and the transparent colour of a Graphic Control Extension.
--
--  What is not the image is transparent: the screen outside the first
--  image's rectangle, and its pixels of the transparent colour, are
--  (0, 0, 0, 0). A pixel whose index is past the end of its colour table is
--  black, as browsers draw it. Later images (animation) are not read yet.
--
--  Use: Read_Header, then give Decode an Image of Image_Size bytes: four
--  (red, green, blue, alpha) for each pixel, rows from the top, each from
--  the left. No other buffer is needed.
package Pictura.GIF with SPARK_Mode is

   --  Pictura's limits: the larger side, and the pixels in all, of the
   --  screen and of the first image alike.
   Max_Side   : constant := 2**16;
   Max_Pixels : constant := 2**26;

   type Header is record
      Width, Height : Natural := 0;   --  the logical screen, grown to hold the first image
      --  The first image's rectangle on the screen.
      Left, Top     : Natural := 0;
      Image_Width   : Natural := 0;
      Image_Height  : Natural := 0;
      Interlaced    : Boolean := False;
      Transparent   : Boolean := False;   --  a transparent colour is given
   end record;

   --  A header Read_Header accepts: within the limits.
   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height) <= Max_Pixels
      and then H.Left < Max_Side and then H.Top < Max_Side
      and then H.Image_Width < Max_Side and then H.Image_Height < Max_Side
      and then Long_Long_Integer (H.Image_Width) * Long_Long_Integer (H.Image_Height) <= Max_Pixels);

   --  The signature, the screen, and the blocks up to the first image's
   --  descriptor. A first image that reaches past the screen makes the
   --  screen larger (as Pillow and Chromium read it), so a screen of 0 by
   --  0, which some encoders write, is as large as the image.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H));

   function Image_Size (H : Header) return Natural is
     (Natural (4 * Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height)))
   with Pre => Valid (H);

   --  The whole file. Result is Too_Small when Image is smaller than the
   --  header asks for; then nothing is written. Truncated when the image's
   --  data ends before its last pixel: the pixels decoded until then are
   --  in Image, the rest transparent.
   procedure Decode
     (Data   : Byte_Array;
      Image  : in out Byte_Array;
      H      : out Header;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Image'Last < Natural'Last,
        Post => (if Result = Ok then Valid (H));

end Pictura.GIF;
