--  DEFLATE (RFC 1951) inside its zlib wrapper (RFC 1950), the compression
--  PNG uses. Stored, fixed and dynamic blocks; no preset dictionary.
--
--  The compressed bytes are either one span of Data or, for PNG, the data
--  of a run of IDAT chunks (or an APNG frame's fdAT chunks): the reader
--  steps over each chunk's CRC, length and type (and an fdAT's sequence
--  number) to the next. (The CRCs and sequence numbers are checked by
--  Pictura.PNG before this runs.)
package Pictura.Inflate with SPARK_Mode is

   type Framing is
     (Plain,        --  the bytes First .. Last of Data
      IDAT_Chunks,  --  First .. Last is the first IDAT's data; more may follow
      fdAT_Chunks); --  First .. Last is the first fdAT's data after its sequence number

   --  Decompress a zlib stream into Output (Output'First ..), checking its
   --  Adler-32. Produced is the number of bytes written. Output that will
   --  not fit is Too_Small; bytes after the stream's end are ignored.
   procedure Decompress
     (Data     : Byte_Array;
      First    : Natural;
      Last     : Integer;
      Frame    : Framing;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   with
     Pre  => Data'Last <= Max_Input
             and then Output'Last < Natural'Last
             and then Output'First in 0 .. Output'Last + 1
             and then First >= Data'First
             and then Last <= Data'Last
             and then First <= Last + 1,
     Post => Produced <= Output'Length;

end Pictura.Inflate;
