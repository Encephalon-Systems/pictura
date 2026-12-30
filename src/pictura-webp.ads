--  WebP (RFC 9649): the RIFF container and its lossless codec, VP8L,
--  decoded to 8-bit RGBA: rows from the top, each from the left, four bytes
--  (red, green, blue, alpha) a pixel.
--
--  A simple file (one VP8L chunk) and an extended one (VP8X, its VP8L
--  chunk, and the metadata chunks, which are skipped) are read. Lossy WebP
--  (a VP8 chunk) and animation (ANIM) are refused with Unsupported.
--
--  Use: Read_Header, then give Decode an Image of Image_Size bytes, Pixels
--  of Pixels_Size elements and Codes of Codes_Size elements. Pixels holds
--  the image and its transforms' data while it is decoded; Codes holds the
--  prefix codes. A file with more groups of prefix codes than Codes holds
--  is refused with Too_Large; Codes_Size holds Max_Groups at the largest
--  colour cache, enough for every encoder known.
package Pictura.WebP with SPARK_Mode is

   --  The format's own limit is 16384 on a side.
   Max_Side   : constant := 16_384;
   Max_Pixels : constant := 2**26;

   --  Pictura's limit on the groups of prefix codes it keeps (libwebp's
   --  encoder writes at most a few hundred).
   Max_Groups : constant := 1024;

   type Header is record
      Width, Height : Natural := 0;
      Alpha         : Boolean := False;   --  the file says alpha is used
      First, Last   : Natural := 0;       --  the VP8L bitstream: Data (First .. Last)
   end record;

   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then H.Width * H.Height <= Max_Pixels
      and then H.First <= H.Last and then H.Last <= Max_Input);

   --  The container and the bitstream's own header.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then H.First >= Data'First and then H.Last <= Data'Last);

   function Image_Size (H : Header) return Natural is (4 * H.Width * H.Height)
   with Pre => Valid (H);

   type Pixel is mod 2**32;   --  alpha, red, green, blue, from the top byte down
   type Pixel_Array is array (Natural range <>) of Pixel;

   type Code_Entry is mod 2**16;
   type Code_Array is array (Natural range <>) of Code_Entry;

   --  The image, and room for its transforms' data, the colour table and
   --  the map of which prefix codes draw which block.
   function Pixels_Size (H : Header) return Natural is
     (H.Width * H.Height + 4 * ((H.Width + 3) / 4) * ((H.Height + 3) / 4) + 256)
   with Pre => Valid (H);

   --  One group of five prefix codes: lengths' counts and symbols in order.
   Group_Size : constant := 5 * 16 + (280 + 2048) + 3 * 256 + 40;
   Codes_Size : constant := Max_Groups * Group_Size;

   --  The whole file. Too_Small when a buffer is smaller than it must be;
   --  then nothing is written. A damaged or truncated bitstream is refused
   --  (Malformed, Truncated), and Image is then undefined.
   procedure Decode
     (Data   : Byte_Array;
      H      : Header;
      Image  : in out Byte_Array;
      Pixels : in out Pixel_Array;
      Codes  : in out Code_Array;
      Result : out Status)
   with Pre => Data'Last <= Max_Input and then Valid (H)
               and then H.First >= Data'First and then H.Last <= Data'Last
               and then Image'Last < Natural'Last and then Pixels'Last < Natural'Last
               and then Codes'Last < Natural'Last;

end Pictura.WebP;
