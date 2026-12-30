--  GIF (GIF87a and GIF89a, the CompuServe specification of 1990), decoded
--  to 8-bit RGBA on the logical screen: the first image, as a browser draws
--  a GIF before its animation starts (Decode), or every frame of its
--  animation in turn (Start, then Next_Frame). Global and local colour
--  tables, interlacing, the transparent colour, the frame's delay and
--  disposal from a Graphic Control Extension, and the loop count from a
--  NETSCAPE2.0 extension.
--
--  What is not drawn is transparent: the screen outside the first image's
--  rectangle, and its pixels of the transparent colour, are (0, 0, 0, 0). A
--  pixel whose index is past the end of its colour table is black, as
--  browsers draw it.
--
--  Use: Read_Header, then give Decode an Image of Image_Size bytes: four
--  (red, green, blue, alpha) for each pixel, rows from the top, each from
--  the left. No other buffer is needed. For the animation, Start and
--  Next_Frame also take a Saved buffer of the same size (a frame whose
--  disposal is Restore is undone from it).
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

   --  ---------------------------------------------------------- animation

   --  What is done with a frame's rectangle before the next frame is drawn
   --  (the Graphic Control Extension's disposal method; 4 to 7, undefined,
   --  are read as None).
   type Disposal_Method is
     (None,       --  not given: left as it is
      Keep,       --  left as it is
      Clear,      --  made transparent (as browsers do; the background colour is not used)
      Restore);   --  put back as it was before the frame was drawn

   type Frame is record
      Left, Top     : Natural := 0;   --  its rectangle on the screen, which may reach past it
      Width, Height : Natural := 0;
      Delay_Time    : Natural := 0;   --  hundredths of a second it is shown for
      Disposal      : Disposal_Method := None;
      Transparent   : Boolean := False;
      Interlaced    : Boolean := False;
   end record;

   --  Where an animation has got to. Read Loops once the first frame is
   --  drawn: the times it is played, 0 for ever (a NETSCAPE2.0 extension
   --  before the first frame), or 1 when the file does not say.
   type Animation is record
      Width, Height : Natural := 0;   --  the screen, as Read_Header gives it
      Palette       : Natural := 0;   --  the global colour table, if any
      Colours       : Natural := 0;
      Next          : Natural := 0;   --  the index in Data of the next block
      Frames        : Natural := 0;   --  the frames drawn so far
      Loops         : Natural := 1;
      Last          : Frame;          --  the frame drawn last, whose disposal comes next
      Ended         : Boolean := False;
   end record;

   function Started (A : Animation; H : Header) return Boolean is
     (A.Width = H.Width and then A.Height = H.Height and then A.Colours <= 256);

   --  Ready to draw the first frame: the canvas made transparent. Result
   --  is Too_Small when Canvas or Saved is smaller than Image_Size (H).
   procedure Start
     (Data   : Byte_Array;
      H      : Header;
      A      : out Animation;
      Canvas : in out Byte_Array;
      Saved  : in out Byte_Array;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (H)
                and then Canvas'Last < Natural'Last and then Saved'Last < Natural'Last,
        Post => (if Result = Ok then Started (A, H));

   --  The next frame, drawn over the last after the last's disposal. Done is
   --  True, and nothing is drawn, after the last frame (the trailer, or the
   --  end of the data where a block would begin, which many files leave
   --  out). A frame whose data ends early gives Truncated, with the pixels
   --  decoded until then drawn; a later call is then Done.
   procedure Next_Frame
     (Data   : Byte_Array;
      H      : Header;
      A      : in out Animation;
      Canvas : in out Byte_Array;
      Saved  : in out Byte_Array;
      F      : out Frame;
      Done   : out Boolean;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (H) and then Started (A, H)
                and then Canvas'Last < Natural'Last and then Saved'Last < Natural'Last,
        Post => Started (A, H);

end Pictura.GIF;
