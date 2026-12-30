--  WebP (RFC 9649): the RIFF container and its lossless codec, VP8L,
--  decoded to 8-bit RGBA: rows from the top, each from the left, four bytes
--  (red, green, blue, alpha) a pixel.
--
--  Both codecs are read: lossless (a VP8L chunk) and lossy (a VP8 chunk,
--  the key frame of RFC 6386, with its alpha plane when an ALPH chunk
--  gives one), in a simple file or an extended one (VP8X, whose metadata
--  chunks are skipped). A lossy image is written as libwebp writes it, so
--  it matches libwebp's own output byte for byte.
--
--  An animation (ANIM, then ANMF frames, each lossless or lossy) is drawn
--  frame by frame on its canvas as libwebp's animation decoder draws it
--  (Start, then Next_Frame): each frame alpha-blended onto the canvas or
--  replacing it, then disposed of (left, or cleared) before the next. The
--  canvas starts transparent; the background colour the file gives is a
--  hint libwebp does not draw, and neither does Pictura. Decode draws an
--  animation's first frame. A still file is an animation of one frame.
--
--  Use: Read_Header, then give Decode an Image of Image_Size bytes, Pixels
--  of Pixels_Size elements and Codes of Codes_Size elements. Pixels holds
--  the image and its transforms' data while it is decoded (a lossy image's
--  Y, U and V planes); Codes holds the prefix codes (of a lossless image,
--  or of a lossy one's alpha). A file with more groups of prefix codes than Codes holds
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
      Lossy         : Boolean := False;   --  VP8, not VP8L
      First, Last   : Natural := 0;       --  the bitstream: Data (First .. Last)
      Alpha_Chunk   : Boolean := False;   --  a lossy image's ALPH chunk,
      Alpha_First   : Natural := 0;       --  Data (Alpha_First .. Alpha_Last)
      Alpha_Last    : Natural := 0;
      --  An animation: Width and Height are its canvas, Data (First ..
      --  Last) its chunks after ANIM, Loops the times it is played (0 for
      --  ever).
      Animated      : Boolean := False;
      Loops         : Natural := 0;
   end record;

   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then H.Width * H.Height <= Max_Pixels
      and then H.First <= H.Last and then H.Last <= Max_Input and then H.Loops < 2**16
      and then (if H.Animated then not H.Lossy and then not H.Alpha_Chunk)
      and then (if H.Alpha_Chunk then H.Alpha_First <= H.Alpha_Last and then H.Alpha_Last <= Max_Input));

   --  H's bitstreams lie in Data.
   function Within (H : Header; Data : Byte_Array) return Boolean is
     (H.First >= Data'First and then H.Last <= Data'Last
      and then (if H.Alpha_Chunk then H.Alpha_First >= Data'First and then H.Alpha_Last <= Data'Last));

   --  The container and the bitstream's own header.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then Within (H, Data));

   function Image_Size (H : Header) return Natural is (4 * H.Width * H.Height)
   with Pre => Valid (H);

   type Pixel is mod 2**32;   --  alpha, red, green, blue, from the top byte down
   type Pixel_Array is array (Natural range <>) of Pixel;

   type Code_Entry is mod 2**16;
   type Code_Array is array (Natural range <>) of Code_Entry;

   --  The image, and room for its transforms' data, the colour table and
   --  the map of which prefix codes draw which block; or for a lossy
   --  image, its planes: Y, U and V for each 16 x 16 macroblock and a word
   --  of its filter settings, 385 words a macroblock.
   function Pixels_Size (H : Header) return Natural is
     (Natural'Max (H.Width * H.Height + 4 * ((H.Width + 3) / 4) * ((H.Height + 3) / 4) + 256,
                   (if H.Lossy or else H.Animated then 385 * ((H.Width + 15) / 16) * ((H.Height + 15) / 16)
                    else 0)))
   with Pre => Valid (H);

   --  One group of five prefix codes: lengths' counts and symbols in order.
   Group_Size : constant := 5 * 16 + (280 + 2048) + 3 * 256 + 40;
   Codes_Size : constant := Max_Groups * Group_Size;

   --  The whole file (an animation's first frame, on its canvas). Too_Small
   --  when a buffer is smaller than it must be; then nothing is written. A
   --  damaged or truncated bitstream is refused (Malformed, Truncated), and
   --  Image is then undefined.
   procedure Decode
     (Data   : Byte_Array;
      H      : Header;
      Image  : in out Byte_Array;
      Pixels : in out Pixel_Array;
      Codes  : in out Code_Array;
      Result : out Status)
   with Pre => Data'Last <= Max_Input and then Valid (H) and then Within (H, Data)
               and then Image'Last < Natural'Last and then Pixels'Last < Natural'Last
               and then Codes'Last < Natural'Last;

   --  ---------------------------------------------------------- animation

   --  What is done with a frame's rectangle before the next is drawn.
   type Disposal_Method is
     (None,         --  left as it is
      Background);  --  made transparent

   type Frame is record
      Left, Top     : Natural := 0;   --  its rectangle on the canvas, inside it
      Width, Height : Natural := 0;
      Duration      : Natural := 0;   --  milliseconds it is shown for
      Blend         : Boolean := True;   --  alpha-blended onto the canvas, or replacing it
      Disposal      : Disposal_Method := None;
      Has_Alpha     : Boolean := False;  --  its bitstream says it has alpha
   end record;

   type Animation is record
      Width, Height : Natural := 0;   --  the canvas, as Read_Header gives it
      Next          : Natural := 0;   --  the index in Data of the next chunk
      Frames        : Natural := 0;   --  the frames drawn so far
      Loops         : Natural := 0;   --  as the header gives it: 0 for ever
      Last          : Frame;          --  the frame drawn last, whose disposal comes next
      Last_Key      : Boolean := False;   --  it was drawn on a cleared canvas
      Ended         : Boolean := False;
   end record;

   function Started (A : Animation; H : Header) return Boolean is
     (A.Width = H.Width and then A.Height = H.Height);

   --  Ready to draw the first frame: the canvas made transparent. Too_Small
   --  when Canvas is smaller than Image_Size (H).
   procedure Start
     (H      : Header;
      A      : out Animation;
      Canvas : in out Byte_Array;
      Result : out Status)
   with Pre  => Valid (H) and then Canvas'Last < Natural'Last,
        Post => (if Result = Ok then Started (A, H));

   --  The next frame, drawn on the canvas after the last one's disposal.
   --  Scratch holds the frame while it is decoded (Image_Size (H) bytes),
   --  and Pixels and Codes are as for Decode. Done is True, and nothing is
   --  drawn, after the last frame. A frame that cannot be read gives its
   --  status, with the canvas as it was (or the last frame disposed of); a
   --  later call is then Done. A frame outside the canvas is Malformed.
   procedure Next_Frame
     (Data    : Byte_Array;
      H       : Header;
      A       : in out Animation;
      Canvas  : in out Byte_Array;
      Scratch : in out Byte_Array;
      Pixels  : in out Pixel_Array;
      Codes   : in out Code_Array;
      F       : out Frame;
      Done    : out Boolean;
      Result  : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (H) and then Within (H, Data) and then Started (A, H)
                and then Canvas'Last < Natural'Last and then Scratch'Last < Natural'Last
                and then Pixels'Last < Natural'Last and then Codes'Last < Natural'Last,
        Post => Started (A, H);

end Pictura.WebP;
