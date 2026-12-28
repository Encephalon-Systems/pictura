--  The decompressions TIFF adds to Deflate: LZW (TIFF 6.0 section 13, the
--  "new-style" codes, high bit first, widening one code early) and
--  PackBits (section 9).
package Pictura.LZW with SPARK_Mode is

   --  Decompress Input into Output from Output'First. Output is filled at
   --  most: data past it is ignored, as libtiff ignores it. Produced is the
   --  number of bytes written.
   procedure Decompress
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   with Pre  => Input'Last < Natural'Last and then Output'Last < Natural'Last
                and then Output'First in 0 .. Output'Last + 1,
        Post => Produced <= Output'Length;

   procedure Unpack_Bits
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   with Pre  => Input'Last < Natural'Last and then Output'Last < Natural'Last
                and then Output'First in 0 .. Output'Last + 1,
        Post => Produced <= Output'Length;

end Pictura.LZW;
