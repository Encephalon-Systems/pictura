--  The two checksums PNG uses: CRC-32 on each chunk (ISO 3309, as PNG's
--  specification gives it) and Adler-32 on the zlib stream (RFC 1950).
--  Both run in pieces: start from Initial, feed each part, and compare.
with Interfaces;

package Pictura.Checksums with SPARK_Mode, Pure is

   subtype Word is Interfaces.Unsigned_32;

   --  CRC-32. The running value is kept inverted, as the specification
   --  does; Final gives the value a file stores.
   CRC_Initial : constant Word := 16#FFFF_FFFF#;
   function CRC_Update (CRC : Word; Data : Byte_Array) return Word;
   function CRC_Final (CRC : Word) return Word is (Interfaces."xor" (CRC, 16#FFFF_FFFF#));

   --  Adler-32: two sums modulo 65521, in one word.
   Adler_Initial : constant Word := 1;
   function Adler_Update (Adler : Word; Data : Byte_Array) return Word
   with Pre => Data'Last < Natural'Last;

end Pictura.Checksums;
