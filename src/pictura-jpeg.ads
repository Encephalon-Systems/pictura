--  JPEG (ITU-T T.81, in JFIF or Exif files): baseline, extended and progressive,
--  8-bit or 12-bit samples, one component (grey), three (YCbCr, or
--  RGB as Adobe's marker or the component names say) or four (CMYK, or
--  YCCK as Adobe's marker says), any sampling, and restart markers;
--  Huffman or arithmetic coding (with its conditioning, DAC).
--  Decoded to 8-bit RGBA, alpha 255.
--
--  The pixels are libjpeg's, exactly: its integer inverse DCT ("islow"),
--  its fancy upsampling of the chroma, and its fixed-point colour
--  conversion, done the same way. Four components are taken as Adobe
--  stores them (inverted: 255 is no ink), as every reader does, and made
--  RGB as Pillow makes them: R = K - K * (255 - C) / 255, rounded as its
--  integer arithmetic rounds. 12-bit samples are decoded as libjpeg-turbo's
--  12-bit decoder does them (its IDCT keeps one bit less, PASS1_BITS 1),
--  and given in 8 bits, each sample shifted right by 4. Lossless and
--  hierarchical JPEG, and 12-bit CMYK, are Unsupported.
--
--  Use: Read_Header, then give Decode a Coefficients of Coefficient_Count,
--  Planes of Plane_Size and an Image of Image_Size: four bytes (red, green,
--  blue, alpha) for each pixel, rows from the top, each from the left.
package Pictura.JPEG with SPARK_Mode is

   --  Pictura's limits: JPEG's own largest side, and the pixels in all.
   Max_Side   : constant := 65_535;
   Max_Pixels : constant := 2**26;

   Max_Components : constant := 4;

   type Coefficient is range -32_768 .. 32_767;
   type Coefficient_Array is array (Natural range <>) of Coefficient;

   subtype Sampling is Natural range 1 .. 4;
   type Factors is array (1 .. Max_Components) of Sampling;

   type Header is record
      Width, Height : Natural := 0;
      Components    : Natural := 0;               --  1, 3 or 4
      H, V          : Factors := [others => 1];   --  each component's sampling
      Progressive   : Boolean := False;
      Arithmetic    : Boolean := False;           --  arithmetic-coded, not Huffman
      Precision     : Natural := 8;               --  bits in a sample: 8 or 12
   end record;

   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height) <= Max_Pixels
      and then H.Components in 1 | 3 | 4
      and then H.Precision in 8 | 12 and then (if H.Precision = 12 then H.Components <= 3));

   --  From the start to the frame header (SOF), the tables before it read
   --  and checked.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then Data'Length >= 4);

   --  The coefficients of every 8x8 block, and the samples they make.
   function Coefficient_Count (H : Header) return Natural
   with Pre => Valid (H), Post => Coefficient_Count'Result in 1 .. H.Components * 4 * (Max_Pixels + 2**22);

   --  A sample is a byte, or two for 12 bits.
   function Plane_Size (H : Header) return Natural is
     (if H.Precision = 12 then 2 * Coefficient_Count (H) else Coefficient_Count (H))
   with Pre => Valid (H);

   function Image_Size (H : Header) return Natural is
     (Natural (4 * Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height)))
   with Pre => Valid (H);

   --  The whole file. Result is Too_Small when a buffer is smaller than
   --  the header asks for; then nothing is written.
   procedure Decode
     (Data         : Byte_Array;
      Coefficients : in out Coefficient_Array;
      Planes       : in out Byte_Array;
      Image        : in out Byte_Array;
      H            : out Header;
      Result       : out Status)
   with Pre  => Data'Last <= Max_Input
                and then Coefficients'Last < Natural'Last and then Planes'Last < Natural'Last
                and then Image'Last < Natural'Last,
        Post => (if Result = Ok then Valid (H));

end Pictura.JPEG;
