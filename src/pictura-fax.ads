--  CCITT fax, as TIFF holds it: Modified Huffman run lengths (TIFF
--  compression 2), Group 3 (T.4, compression 3, one- or two-dimensional)
--  and Group 4 (T.6, compression 4).
--
--  The rows come out packed, a bit a pixel, the first pixel in the high
--  bit, each row starting on a byte: 0 for white and 1 for black, as libtiff
--  writes them; the page's PhotometricInterpretation says what they show.
--
--  Two-dimensional coding reads each row against the one above it, and
--  that row is read back from Output, where it was just written: no list of
--  changes is kept, so nothing is allocated and nothing grows with the width.
--  Uncompressed mode (T.4's extension) is refused as Unsupported.
package Pictura.Fax with SPARK_Mode is

   type Coding is
     (Huffman_RLE,   --  compression 2: each row one-dimensional, from a byte
      Group_3,       --  compression 3: rows after an EOL, 2D when Two_D
      Group_4);      --  compression 4: every row two-dimensional, no EOLs

   Max_Width : constant := 2**24;
   Max_Bytes : constant := 2**27;   --  the bits of the input then count in a Natural

   function Row_Bytes (Width : Positive) return Positive is ((Width + 7) / 8)
   with Pre => Width <= Max_Width;

   --  Decompress Rows rows of Width pixels from Input into Output from
   --  Output'First. Two_D: T4Options bit 0 (for Group_3 only). Produced is
   --  the bytes written, Rows * Row_Bytes (Width) on success.
   procedure Decompress
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Width    : Positive;
      Rows     : Natural;
      Mode     : Coding;
      Two_D    : Boolean;
      Produced : out Natural;
      Result   : out Status)
   with Pre  => Width <= Max_Width and then Input'Length <= Max_Bytes
                and then Input'Last < Natural'Last and then Output'Last < Natural'Last
                and then Output'First in 0 .. Output'Last + 1
                and then Long_Long_Integer (Rows) * Long_Long_Integer (Row_Bytes (Width))
                         <= Long_Long_Integer (Output'Length),
        Post => Produced <= Output'Length;

end Pictura.Fax;
