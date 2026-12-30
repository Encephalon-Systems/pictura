--  PNG (ISO/IEC 15948, the W3C PNG specification): every colour type and
--  bit depth, Adam7 interlacing, and transparency from tRNS, decoded to
--  8-bit RGBA. Ancillary chunks other than tRNS are skipped (no gamma or
--  colour-space correction), as most viewers draw PNG.
--
--  Use: Read_Header, then give Decode a Scratch of Scratch_Size bytes and an
--  Image of Image_Size: four bytes (red, green, blue, alpha) for each pixel,
--  rows from the top, each from the left.
--
--  An animated PNG (APNG: acTL, fcTL and fdAT chunks) is drawn frame by
--  frame (Start, then Next_Frame) on a canvas of the image's size, which
--  starts transparent: each frame drawn over what is there or replacing
--  it, then disposed of (left, cleared, or put back as it was). Decode
--  draws the default image (the IDAT data), as a viewer without APNG
--  does; it is the animation's first frame unless the file says not. A PNG
--  that is not animated is an animation of one frame.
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

   --  The whole file (an APNG's default image). Result is Too_Small when
   --  Scratch or Image is smaller than the header asks for; then nothing is
   --  written.
   procedure Decode
     (Data    : Byte_Array;
      Scratch : in out Byte_Array;
      Image   : in out Byte_Array;
      H       : out Header;
      Result  : out Status)
   with Pre  => Data'Last <= Max_Input
                and then Scratch'Last < Natural'Last and then Image'Last < Natural'Last,
        Post => (if Result = Ok then Valid (H));

   --  ---------------------------------------------------------- animation

   --  What is done with a frame's rectangle before the next is drawn.
   type Disposal_Method is
     (None,         --  left as it is
      Background,   --  made transparent
      Previous);    --  put back as it was before the frame (cleared, for the first frame)

   type Frame is record
      Left, Top     : Natural := 0;   --  its rectangle on the canvas, inside it
      Width, Height : Natural := 0;
      --  Shown for Delay_Num / Delay_Den seconds (a denominator of 0 is
      --  given as 100, as the format says).
      Delay_Num     : Natural := 0;
      Delay_Den     : Natural := 100;
      Disposal      : Disposal_Method := None;
      Blend         : Boolean := False;   --  drawn over the canvas (OVER), or replacing it (SOURCE)
   end record;

   type Palette_Entry is record
      R, G, B, A : Byte := 0;
   end record;
   type Palette is array (Natural range 0 .. 255) of Palette_Entry;

   type Animation is record
      Width, Height : Natural := 0;     --  the canvas: the image's size
      Animated      : Boolean := False; --  an acTL chunk before the image data
      Frame_Count   : Natural := 1;     --  as acTL gives it
      Loops         : Natural := 0;     --  the times it is played, 0 for ever
      Frames        : Natural := 0;     --  the frames drawn so far
      Next          : Natural := 0;     --  the index in Data of the next chunk
      Sequence      : Natural := 0;     --  the sequence number the next fcTL or fdAT must have
      Seen_IDAT     : Boolean := False; --  the image data is behind
      Last          : Frame;            --  the frame drawn last, whose disposal comes next
      Ended         : Boolean := False;
      --  The palette and transparency, read once.
      Colours       : Palette := [others => (A => 255, others => 0)];
      Entries       : Natural := 0;
      Has_Key       : Boolean := False;
      Key_16, Key_G16, Key_B16 : Natural := 0;
   end record;

   function Started (A : Animation; H : Header) return Boolean is
     (A.Width = H.Width and then A.Height = H.Height and then A.Entries <= 256 and then A.Sequence <= 2**30
      and then A.Key_16 < 2**16 and then A.Key_G16 < 2**16 and then A.Key_B16 < 2**16);

   --  Ready to draw the first frame: the chunks before the image data read
   --  (acTL, PLTE, tRNS; their CRCs checked) and the canvas made
   --  transparent. Too_Small when Canvas is smaller than Image_Size (H).
   procedure Start
     (Data   : Byte_Array;
      H      : Header;
      A      : out Animation;
      Canvas : in out Byte_Array;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (H) and then Data'Length >= 33
                and then Canvas'Last < Natural'Last,
        Post => (if Result = Ok then Started (A, H));

   --  The next frame, drawn on the canvas after the last one's disposal.
   --  Saved holds what a frame disposed of as Previous covered, Frame_Image
   --  the frame's own pixels (each Image_Size (H) bytes), and Scratch is as
   --  for Decode. Done is True, and nothing is drawn, after the last frame
   --  (IEND, or as many frames as acTL says). A frame that cannot be read
   --  gives its status; a later call is then Done.
   procedure Next_Frame
     (Data        : Byte_Array;
      H           : Header;
      A           : in out Animation;
      Canvas      : in out Byte_Array;
      Saved       : in out Byte_Array;
      Frame_Image : in out Byte_Array;
      Scratch     : in out Byte_Array;
      F           : out Frame;
      Done        : out Boolean;
      Result      : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (H) and then Data'Length >= 33 and then Started (A, H)
                and then Canvas'Last < Natural'Last and then Saved'Last < Natural'Last
                and then Frame_Image'Last < Natural'Last and then Scratch'Last < Natural'Last,
        Post => Started (A, H);

end Pictura.PNG;
