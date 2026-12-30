--  Pictura ("painting"): picture decoders in SPARK (PNG, JPEG, TIFF, GIF, WebP). See README.md.
--
--  Nothing here allocates: the caller gives every buffer, sized from the
--  image's header, and a file that does not fit is refused, never read past.
package Pictura with SPARK_Mode, Pure is

   type Byte is mod 2**8;
   type Byte_Array is array (Natural range <>) of Byte;

   --  The largest file read. Indexes up to it leave room to add a chunk's
   --  12 bytes of framing without overflow.
   Max_Input : constant := 2**30;

   type Status is
     (Ok,
      Truncated,       --  the data ends before it should
      Malformed,       --  the data breaks its format's rules
      Bad_Checksum,    --  a CRC-32 or Adler-32 does not match
      Unsupported,     --  well formed, but a feature Pictura does not read
      Too_Large,       --  larger than Pictura's limits
      Too_Small);      --  a buffer the caller gave is too small

end Pictura;
