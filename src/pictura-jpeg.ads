--  JPEG (ITU-T T.81, in JFIF or Exif files): baseline and progressive,
--  Huffman-coded, 8-bit samples, one component (grey) or three (YCbCr, or
--  RGB as Adobe's marker or the component names say), any sampling, and
--  restart markers. Decoded to 8-bit RGBA, alpha 255.
--
--  The pixels are libjpeg's, exactly: its integer inverse DCT ("islow"),
--  its fancy upsampling of the chroma, and its fixed-point colour
--  conversion, done the same way. Arithmetic coding, 12-bit samples,
--  lossless and hierarchical JPEG, and four components (CMYK) are
--  Unsupported.
--
--  Use: Read_Header, then give Decode a Coefficients of Coefficient_Count,
--  Planes of Plane_Size and an Image of Image_Size: four bytes (red, green,
--  blue, alpha) for each pixel, rows from the top, each from the left.
package Pictura.JPEG with SPARK_Mode is

   --  Pictura's limits: JPEG's own largest side, and the pixels in all.
   Max_Side   : constant := 65_535;
   Max_Pixels : constant := 2**26;

   Max_Components : constant := 3;

   type Coefficient is range -32_768 .. 32_767;
   type Coefficient_Array is array (Natural range <>) of Coefficient;

   subtype Sampling is Natural range 1 .. 4;
   type Factors is array (1 .. Max_Components) of Sampling;

   type Header is record
      Width, Height : Natural := 0;
      Components    : Natural := 0;               --  1 or 3
      H, V          : Factors := [others => 1];   --  each component's sampling
      Progressive   : Boolean := False;
   end record;

   function Valid (H : Header) return Boolean is
     (H.Width in 1 .. Max_Side and then H.Height in 1 .. Max_Side
      and then Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height) <= Max_Pixels
      and then H.Components in 1 | 3);

   --  From the start to the frame header (SOF), the tables before it read
   --  and checked.
   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then Data'Length >= 4);

   --  The coefficients of every 8x8 block, and the samples they make.
   function Coefficient_Count (H : Header) return Natural
   with Pre => Valid (H), Post => Coefficient_Count'Result in 1 .. 3 * 4 * (Max_Pixels + 2**22);

   function Plane_Size (H : Header) return Natural is (Coefficient_Count (H))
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
