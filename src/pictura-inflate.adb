with Interfaces; use Interfaces;
with Pictura.Checksums;

package body Pictura.Inflate with SPARK_Mode is

   ------------------------------------------------------------------------
   --  Reading bits. A failure (the input ends) is sticky: every later read
   --  gives zeros, and the caller looks at Failed when it next decides.
   ------------------------------------------------------------------------

   type Reader is record
      Pos      : Natural := 0;        --  the next byte of Data
      Seg_Last : Integer := -1;       --  the last byte of the current span
      Chunked  : Boolean := False;
      Frames   : Boolean := False;    --  the chunks are fdAT, not IDAT
      Bits     : Unsigned_32 := 0;    --  bits read but not used, low first
      Count    : Natural := 0;        --  how many
      Failed   : Boolean := False;
   end record;

   function Valid (Data : Byte_Array; R : Reader) return Boolean is
     (R.Pos >= Data'First and then R.Pos <= Data'Last + 1
      and then R.Seg_Last <= Data'Last and then R.Count <= 24)
   with Pre => Data'Last <= Max_Input;

   function Big_Endian (B0, B1, B2, B3 : Byte) return Unsigned_32 is
     (Shift_Left (Unsigned_32 (B0), 24) or Shift_Left (Unsigned_32 (B1), 16)
      or Shift_Left (Unsigned_32 (B2), 8) or Unsigned_32 (B3));

   procedure Next_Byte (Data : Byte_Array; R : in out Reader; B : out Byte)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R),
        Post => Valid (Data, R) and then R.Count = R.Count'Old and then R.Pos >= R.Pos'Old
   is
   begin
      B := 0;
      loop
         pragma Loop_Invariant (Valid (Data, R) and then R.Count = R.Count'Loop_Entry
                                and then R.Pos >= R.Pos'Loop_Entry);
         pragma Loop_Variant (Increases => R.Pos);
         if R.Pos <= R.Seg_Last then
            B := Data (R.Pos);
            R.Pos := R.Pos + 1;
            return;
         elsif not R.Chunked or else R.Failed or else R.Pos > Data'Last - 11 then
            R.Failed := True;
            return;
         end if;
         --  The span ended: Pos is the chunk's CRC; then the next chunk's
         --  length and type. Only another IDAT (or fdAT) carries on.
         declare
            P : constant Natural := R.Pos;
            L : constant Unsigned_32 :=
              Big_Endian (Data (P + 4), Data (P + 5), Data (P + 6), Data (P + 7));
         begin
            if (if R.Frames
                then Data (P + 8) /= 102 or else Data (P + 9) /= 100 or else L < 4   --  "fdAT"
                else Data (P + 8) /= 73 or else Data (P + 9) /= 68)                  --  "IDAT"
              or else Data (P + 10) /= 65 or else Data (P + 11) /= 84
              or else L > Unsigned_32 (Data'Last - (P + 11))
            then
               R.Failed := True;
               return;
            end if;
            R.Seg_Last := P + 11 + Natural (L);
            R.Pos := P + (if R.Frames then 16 else 12);   --  past an fdAT's sequence number
         end;
      end loop;
   end Next_Byte;

   procedure Need (Data : Byte_Array; R : in out Reader; N : Natural)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R) and then N <= 16,
        Post => Valid (Data, R) and then R.Count >= N
   is
      B : Byte;
   begin
      while R.Count < N loop
         pragma Loop_Invariant (Valid (Data, R) and then R.Count < N);
         pragma Loop_Variant (Increases => R.Count);
         Next_Byte (Data, R, B);
         R.Bits := R.Bits or Shift_Left (Unsigned_32 (B), R.Count);
         R.Count := R.Count + 8;
      end loop;
   end Need;

   Pow : constant array (0 .. 16) of Natural :=
     [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536];

   procedure Get_Bits (Data : Byte_Array; R : in out Reader; N : Natural; V : out Natural)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R) and then N <= 16,
        Post => Valid (Data, R) and then V < Pow (N)
   is
   begin
      Need (Data, R, N);
      V := Natural (R.Bits and Unsigned_32 (Pow (N) - 1));
      if V >= Pow (N) then   --  cannot be: the mask has N bits
         V := 0;
      end if;
      R.Bits := Shift_Right (R.Bits, N);
      R.Count := R.Count - N;
   end Get_Bits;

   ------------------------------------------------------------------------
   --  Canonical Huffman codes, as RFC 1951 3.2.2 and zlib's puff.c build
   --  them: how many codes of each length, and the symbols in code order.
   ------------------------------------------------------------------------

   Max_Bits    : constant := 15;
   Max_Symbols : constant := 320;   --  288 literal/length + 32 distance

   subtype Symbol_Index is Natural range 0 .. Max_Symbols - 1;
   subtype Code_Length is Natural range 0 .. Max_Bits;

   type Count_Array is array (0 .. Max_Bits) of Natural;
   type Symbol_Array is array (Symbol_Index) of Symbol_Index;
   type Length_Array is array (Symbol_Index) of Code_Length;

   type Huffman is record
      Count  : Count_Array := [others => 0];
      Symbol : Symbol_Array := [others => 0];
   end record;

   --  Build H from Lengths (First .. First + N - 1). Left is what the code
   --  leaves unused: 0 complete, above 0 incomplete, below 0 over-full
   --  (never a valid code).
   procedure Build
     (H : out Huffman; Lengths : Length_Array; First, N : Natural; Left : out Integer)
   with Pre => N <= Max_Symbols and then First <= Max_Symbols - N
   is
      Offs : Count_Array := [others => 0];
   begin
      H := (others => <>);
      for S in First .. First + N - 1 loop
         pragma Loop_Invariant (for all L in Count_Array'Range => H.Count (L) <= S - First);
         H.Count (Lengths (S)) := H.Count (Lengths (S)) + 1;
      end loop;
      if H.Count (0) = N then
         Left := 0;   --  no codes: complete, and nothing can be decoded
         return;
      end if;

      Left := 1;
      for L in 1 .. Max_Bits loop
         pragma Loop_Invariant (Left >= 0 and then Left <= Pow (L - 1));
         Left := Left * 2 - H.Count (L);
         if Left < 0 then
            return;
         end if;
      end loop;

      for L in 1 .. Max_Bits - 1 loop
         pragma Loop_Invariant (for all K in 1 .. L => Offs (K) <= (K - 1) * Max_Symbols);
         Offs (L + 1) := Offs (L) + H.Count (L);
      end loop;
      for S in First .. First + N - 1 loop
         pragma Loop_Invariant (for all K in 1 .. Max_Bits => Offs (K) <= (K - 1) * Max_Symbols + (S - First));
         declare
            L : constant Code_Length := Lengths (S);
         begin
            if L /= 0 then
               if Offs (L) <= Symbol_Index'Last then
                  H.Symbol (Offs (L)) := S - First;
               end if;
               Offs (L) := Offs (L) + 1;
            end if;
         end;
      end loop;
   end Build;

   --  The next symbol in H's code, or -1 for a code H does not have.
   procedure Decode (Data : Byte_Array; R : in out Reader; H : Huffman; Symbol : out Integer)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R),
        Post => Valid (Data, R) and then Symbol in -1 .. Symbol_Index'Last
   is
      Code  : Natural := 0;   --  the bits read so far, first bit highest
      First : Natural := 0;   --  the first code of the current length
      Index : Natural := 0;   --  the first symbol of the current length
      Bit   : Natural;
   begin
      for Len in 1 .. Max_Bits loop
         pragma Loop_Invariant (Valid (Data, R));
         pragma Loop_Invariant (First <= Code and then Code < Pow (Len - 1));
         pragma Loop_Invariant (Index <= (Len - 1) * Natural'(2**20));
         Get_Bits (Data, R, 1, Bit);
         Code := Code * 2 + Bit;
         First := First * 2;
         declare
            Count : constant Natural := Natural'Min (H.Count (Len), 2**20);
         begin
            if Code < First + Count then
               if Index + (Code - First) <= Symbol_Index'Last then
                  Symbol := H.Symbol (Index + (Code - First));
               else
                  Symbol := -1;
               end if;
               return;
            end if;
            Index := Index + Count;
            First := First + Count;
         end;
      end loop;
      Symbol := -1;
   end Decode;

   ------------------------------------------------------------------------
   --  The blocks.
   ------------------------------------------------------------------------

   Length_Base : constant array (0 .. 28) of Natural :=
     [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
      35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
   Length_Extra : constant array (0 .. 28) of Natural :=
     [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
      3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
   Distance_Base : constant array (0 .. 29) of Natural :=
     [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
      257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
   Distance_Extra : constant array (0 .. 29) of Natural :=
     [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
      7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];

   --  Decode one block's symbols with the codes Lit and Dist into Output
   --  from Next, up to the end-of-block symbol.
   procedure Codes
     (Data   : Byte_Array;
      R      : in out Reader;
      Lit    : Huffman;
      Dist   : Huffman;
      Output : in out Byte_Array;
      Next   : in out Natural;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R)
                and then Output'Last < Natural'Last
                and then Next >= Output'First and then Next <= Output'Last + 1,
        Post => Valid (Data, R) and then Next >= Output'First and then Next <= Output'Last + 1
   is
      Symbol, Extra, Distance_Symbol : Integer;
      Length, Distance : Natural;
   begin
      loop
         pragma Loop_Invariant (Valid (Data, R)
                                and then Next >= Output'First and then Next <= Output'Last + 1);
         pragma Loop_Variant (Increases => Next);
         Decode (Data, R, Lit, Symbol);
         if R.Failed then
            Result := Truncated;
            return;
         elsif Symbol < 0 or else Symbol > 285 then
            Result := Malformed;
            return;
         elsif Symbol = 256 then
            Result := Ok;
            return;
         elsif Symbol < 256 then
            if Next > Output'Last then
               Result := Too_Small;
               return;
            end if;
            Output (Next) := Byte (Symbol);
            Next := Next + 1;
         else
            Get_Bits (Data, R, Length_Extra (Symbol - 257), Extra);
            Length := Length_Base (Symbol - 257) + Extra;
            Decode (Data, R, Dist, Distance_Symbol);
            if R.Failed then
               Result := Truncated;
               return;
            elsif Distance_Symbol < 0 or else Distance_Symbol > 29 then
               Result := Malformed;
               return;
            end if;
            Get_Bits (Data, R, Distance_Extra (Distance_Symbol), Extra);
            Distance := Distance_Base (Distance_Symbol) + Extra;
            if R.Failed then
               Result := Truncated;
               return;
            elsif Distance > Next - Output'First then
               Result := Malformed;   --  before the start of the output
               return;
            elsif Length > Output'Last - Next + 1 then
               Result := Too_Small;
               return;
            end if;
            for K in 0 .. Length - 1 loop
               pragma Loop_Invariant (Next = Next'Loop_Entry + K);
               Output (Next) := Output (Next - Distance);
               Next := Next + 1;
            end loop;
         end if;
      end loop;
   end Codes;

   procedure Stored
     (Data   : Byte_Array;
      R      : in out Reader;
      Output : in out Byte_Array;
      Next   : in out Natural;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R)
                and then Output'Last < Natural'Last
                and then Next >= Output'First and then Next <= Output'Last + 1,
        Post => Valid (Data, R) and then Next >= Output'First and then Next <= Output'Last + 1
   is
      Len, NLen, V : Natural;
      B : Byte;
   begin
      --  To a byte boundary, then LEN and its complement.
      R.Bits := Shift_Right (R.Bits, R.Count mod 8);
      R.Count := R.Count - R.Count mod 8;
      Get_Bits (Data, R, 16, Len);
      Get_Bits (Data, R, 16, NLen);
      if R.Failed then
         Result := Truncated;
         return;
      elsif Len + NLen /= 65_535 then
         Result := Malformed;
         return;
      elsif Len > Output'Last - Next + 1 then
         Result := Too_Small;
         return;
      end if;
      for K in 1 .. Len loop
         pragma Loop_Invariant (Valid (Data, R) and then Next = Next'Loop_Entry + K - 1);
         if R.Count >= 8 then   --  a whole byte still in the bit buffer
            Get_Bits (Data, R, 8, V);
            B := Byte (V);
         else
            Next_Byte (Data, R, B);
         end if;
         Output (Next) := B;
         Next := Next + 1;
      end loop;
      Result := (if R.Failed then Truncated else Ok);
   end Stored;

   procedure Fixed_Codes (Lit, Dist : out Huffman) is
      Lengths : Length_Array := [others => 0];
      Left    : Integer;
   begin
      Lengths (0 .. 143) := [others => 8];
      Lengths (144 .. 255) := [others => 9];
      Lengths (256 .. 279) := [others => 7];
      Lengths (280 .. 287) := [others => 8];
      Build (Lit, Lengths, 0, 288, Left);
      Lengths (0 .. 29) := [others => 5];
      Build (Dist, Lengths, 0, 30, Left);
   end Fixed_Codes;

   Order : constant array (0 .. 18) of Natural :=
     [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

   procedure Dynamic_Codes
     (Data : Byte_Array; R : in out Reader; Lit, Dist : out Huffman; Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Valid (Data, R),
        Post => Valid (Data, R)
   is
      NLen, NDist, NCode : Natural;
      Lengths : Length_Array := [others => 0];
      Lencode : Huffman;
      Left    : Integer;
      Index   : Natural := 0;

      --  The code-length code (3.2.7): NCode lengths of 3 bits, in Order,
      --  built into Lencode, which must be complete.
      procedure Read_Code_Length_Code
      with Pre  => Data'Last <= Max_Input and then Valid (Data, R) and then NCode <= 19,   --  for the prover
           Post => Valid (Data, R)
      is
         V : Natural;
      begin
         for K in 0 .. NCode - 1 loop
            pragma Loop_Invariant (Valid (Data, R));
            Get_Bits (Data, R, 3, V);
            Lengths (Order (K)) := V;
         end loop;
         Build (Lencode, Lengths, 0, 19, Left);
         if R.Failed then
            Result := Truncated;
         elsif Left /= 0 then
            Result := Malformed;   --  the code-length code must be complete
         else
            Result := Ok;
         end if;
      end Read_Code_Length_Code;

      --  The NLen + NDist code lengths, read through Lencode: 0 to 15 is a
      --  length, 16 repeats the last one 3 to 6 times, 17 and 18 give a run
      --  of zeros (3 to 10, 11 to 138).
      procedure Read_Lengths
      with Pre  => Data'Last <= Max_Input and then Valid (Data, R)   --  for the prover
                     and then NLen <= 286 and then NDist <= 30,
           Post => Valid (Data, R)
      is
         V, Repeat : Natural;
         Symbol    : Integer;
         Fill      : Code_Length;
      begin
         Lengths := [others => 0];
         Index := 0;
         while Index < NLen + NDist loop
            pragma Loop_Invariant (Valid (Data, R) and then Index < NLen + NDist);
            pragma Loop_Variant (Increases => Index);
            Decode (Data, R, Lencode, Symbol);
            if R.Failed then
               Result := Truncated;
               return;
            elsif Symbol < 0 or else Symbol > 18 then
               Result := Malformed;
               return;
            elsif Symbol < 16 then
               Lengths (Index) := Symbol;
               Index := Index + 1;
            else
               if Symbol = 16 then
                  if Index = 0 then
                     Result := Malformed;   --  nothing to repeat
                     return;
                  end if;
                  Fill := Lengths (Index - 1);
                  Get_Bits (Data, R, 2, V);
                  Repeat := 3 + V;
               elsif Symbol = 17 then
                  Fill := 0;
                  Get_Bits (Data, R, 3, V);
                  Repeat := 3 + V;
               else
                  Fill := 0;
                  Get_Bits (Data, R, 7, V);
                  Repeat := 11 + V;
               end if;
               if Repeat > NLen + NDist - Index then
                  Result := Malformed;
                  return;
               end if;
               for K in 1 .. Repeat loop
                  pragma Loop_Invariant (Index = Index'Loop_Entry + K - 1);
                  Lengths (Index) := Fill;
                  Index := Index + 1;
               end loop;
            end if;
         end loop;
         Result := Ok;
      end Read_Lengths;

   begin
      Lit := (others => <>);
      Dist := (others => <>);
      Get_Bits (Data, R, 5, NLen);
      NLen := NLen + 257;
      Get_Bits (Data, R, 5, NDist);
      NDist := NDist + 1;
      Get_Bits (Data, R, 4, NCode);
      NCode := NCode + 4;
      if R.Failed then
         Result := Truncated;
         return;
      elsif NLen > 286 or else NDist > 30 then
         Result := Malformed;
         return;
      end if;

      Read_Code_Length_Code;
      if Result /= Ok then
         return;
      end if;
      Read_Lengths;
      if Result /= Ok then
         return;
      end if;

      if Lengths (256) = 0 then
         Result := Malformed;   --  no end-of-block code
         return;
      end if;

      --  An incomplete code is allowed only when it is a single code.
      Build (Lit, Lengths, 0, NLen, Left);
      if Left < 0 or else (Left > 0 and then NLen - Natural'Min (Lit.Count (0), NLen) /= 1) then
         Result := Malformed;
         return;
      end if;
      Build (Dist, Lengths, NLen, NDist, Left);
      if Left < 0 or else (Left > 0 and then NDist - Natural'Min (Dist.Count (0), NDist) /= 1) then
         Result := Malformed;
         return;
      end if;
      Result := Ok;
   end Dynamic_Codes;

   procedure Decompress
     (Data     : Byte_Array;
      First    : Natural;
      Last     : Integer;
      Frame    : Framing;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   is
      R : Reader := (Pos => First, Seg_Last => Last, Chunked => Frame /= Plain, Frames => Frame = fdAT_Chunks,
                     others => <>);
      Next : Natural := Output'First;
      CMF, FLG, Final, Kind, V : Natural;
      Lit, Dist : Huffman;
      Stored_Adler : Unsigned_32 := 0;
   begin
      Produced := 0;

      --  The zlib header: method 8 (deflate), a window of at most 32K, no
      --  dictionary, and its check bits.
      Get_Bits (Data, R, 8, CMF);
      Get_Bits (Data, R, 8, FLG);
      if R.Failed then
         Result := Truncated;
         return;
      elsif CMF mod 16 /= 8 or else CMF / 16 > 7 or else (CMF * 256 + FLG) mod 31 /= 0 then
         Result := Malformed;
         return;
      elsif FLG / 32 mod 2 = 1 then
         Result := Unsupported;   --  a preset dictionary
         return;
      end if;

      --  Each block takes at least 3 bits, so there are no more blocks than this.
      for Block in 0 .. 3 * Long_Long_Integer (Data'Last - First + 2) loop
         pragma Loop_Invariant (Valid (Data, R)
                                and then Next >= Output'First and then Next <= Output'Last + 1);
         Get_Bits (Data, R, 1, Final);
         Get_Bits (Data, R, 2, Kind);
         if R.Failed then
            Result := Truncated;
            Produced := Next - Output'First;
            return;
         end if;
         case Kind is
            when 0 =>
               Stored (Data, R, Output, Next, Result);
            when 1 =>
               Fixed_Codes (Lit, Dist);
               Codes (Data, R, Lit, Dist, Output, Next, Result);
            when 2 =>
               Dynamic_Codes (Data, R, Lit, Dist, Result);
               if Result = Ok then
                  Codes (Data, R, Lit, Dist, Output, Next, Result);
               end if;
            when others =>
               Result := Malformed;
         end case;
         Produced := Next - Output'First;
         if Result /= Ok then
            return;
         end if;

         if Final = 1 then
            --  The Adler-32 of the output, big-endian, from a byte boundary.
            R.Bits := Shift_Right (R.Bits, R.Count mod 8);
            R.Count := R.Count - R.Count mod 8;
            for K in 1 .. 4 loop
               pragma Loop_Invariant (Valid (Data, R));
               Get_Bits (Data, R, 8, V);
               Stored_Adler := Shift_Left (Stored_Adler, 8) or Unsigned_32 (V);
            end loop;
            if R.Failed then
               Result := Truncated;
            elsif Stored_Adler
              /= Checksums.Adler_Update (Checksums.Adler_Initial, Output (Output'First .. Next - 1))
            then
               Result := Bad_Checksum;
            else
               Result := Ok;
            end if;
            return;
         end if;
      end loop;
      Result := Malformed;   --  cannot be reached: blocks without end
   end Decompress;

end Pictura.Inflate;
