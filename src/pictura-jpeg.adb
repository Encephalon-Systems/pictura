with Interfaces; use Interfaces;

package body Pictura.JPEG with SPARK_Mode is

   --  Big numbers for the transform: no overflow is possible in 64 bits.
   subtype Wide is Long_Long_Integer;

   --  Powers (N) = 2**N: a table, which the prover reads more easily than 2**N.
   Powers : constant array (0 .. 16) of Positive range 1 .. 65_536 :=
     [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536];

   subtype Component_Index is Positive range 1 .. Max_Components;
   subtype Block_Number is Natural range 0 .. 8 * Max_Side;   --  a block's column or row
   subtype Place is Natural range 0 .. 32 * Max_Side;         --  a sample's column or row
   subtype Level is Natural range 0 .. 255;
   subtype Sample_Value is Natural range 0 .. 4095;          --  8 or 12 bits

   ------------------------------------------------------------------------
   --  Tables
   ------------------------------------------------------------------------

   --  The zigzag order: Natural_Order (K) is where coefficient K of a scan
   --  goes in the block. Past 63 it stays at 63, as libjpeg's, so a corrupt
   --  run cannot write outside the block.
   Natural_Order : constant array (0 .. 79) of Natural range 0 .. 63 :=
     [0,  1,  8, 16,  9,  2,  3, 10,
      17, 24, 32, 25, 18, 11,  4,  5,
      12, 19, 26, 33, 40, 48, 41, 34,
      27, 20, 13,  6,  7, 14, 21, 28,
      35, 42, 49, 56, 57, 50, 43, 36,
      29, 22, 15, 23, 30, 37, 44, 51,
      58, 59, 52, 45, 38, 31, 39, 46,
      53, 60, 61, 54, 47, 55, 62, 63,
      63, 63, 63, 63, 63, 63, 63, 63,
      63, 63, 63, 63, 63, 63, 63, 63];

   type Quant_Table is array (0 .. 63) of Natural range 0 .. 65_535;   --  in the block's natural order

   type Code_Counts is array (1 .. 16) of Natural range 0 .. 255;
   type Code_Values is array (0 .. 255) of Level;
   type Code_Limits is array (1 .. 17) of Integer;

   --  A Huffman table as libjpeg's slow decoder holds it: the largest code
   --  of each length (-1 for none), and where its values start.
   type Huffman is record
      Defined  : Boolean := False;
      Values   : Code_Values := [others => 0];
      Max_Code : Code_Limits := [others => -1];
      Min_Code : Code_Limits := [others => 0];
      Val_Ptr  : Code_Limits := [others => 0];
      Count    : Natural := 0;   --  how many values
   end record;
   type Huffman_Set is array (0 .. 3) of Huffman;

   type Component is record
      Id            : Byte := 0;
      H, V          : Sampling := 1;
      Quant         : Natural range 0 .. 3 := 0;
      Latched       : Boolean := False;    --  its quantisation table is fixed
      Table         : Quant_Table := [others => 0];
      Width, Height : Natural range 0 .. 4 * Max_Side := 0;   --  its own samples (downsampled)
      Blocks_W      : Natural range 0 .. 4 * Max_Side := 0;   --  blocks stored, padded to whole MCUs
      Blocks_H      : Natural range 0 .. 4 * Max_Side := 0;
      Coef_First    : Natural := 0;        --  where its blocks start in Coefficients
      Plane_First   : Natural := 0;        --  and its samples in Planes
      DC_Table      : Natural range 0 .. 3 := 0;
      AC_Table      : Natural range 0 .. 3 := 0;
      Last_DC       : Integer range -2**20 .. 2**20 := 0;
      DC_Context    : Natural range 0 .. 16 := 0;   --  arithmetic coding's, F.1.4.4.1.2
   end record;
   type Component_Array is array (1 .. Max_Components) of Component;

   function Big_Endian_16 (Data : Byte_Array; At_Byte : Natural) return Natural is
     (Natural (Data (At_Byte)) * 256 + Natural (Data (At_Byte + 1)))
   with Pre => At_Byte >= Data'First and then At_Byte < Data'Last;

   function Ceiling_Div (A, B : Natural) return Natural is ((A + B - 1) / B)
   with Pre => B in 1 .. 64 and then A <= 4 * Max_Side, Post => Ceiling_Div'Result <= A;

   function Max_H (H : Header) return Sampling is
     (if H.Components = 1 then H.H (1)
      else Sampling'Max (Sampling'Max (H.H (1), H.H (2)),
                         Sampling'Max (H.H (3), (if H.Components = 4 then H.H (4) else 1))));
   function Max_V (H : Header) return Sampling is
     (if H.Components = 1 then H.V (1)
      else Sampling'Max (Sampling'Max (H.V (1), H.V (2)),
                         Sampling'Max (H.V (3), (if H.Components = 4 then H.V (4) else 1))));

   --  MCUs across and down for an interleaved image.
   function MCUs_Across (H : Header) return Positive is
     (Natural'Max (1, Ceiling_Div (H.Width, 8 * Max_H (H))))
   with Pre => Valid (H), Post => MCUs_Across'Result <= Max_Side;
   function MCUs_Down (H : Header) return Positive is
     (Natural'Max (1, Ceiling_Div (H.Height, 8 * Max_V (H))))
   with Pre => Valid (H), Post => MCUs_Down'Result <= Max_Side;

   --  Blocks stored for component C: whole MCUs (one component is its own MCU).
   function Blocks_Across (H : Header; C : Positive) return Positive is
     (if H.Components = 1 then Natural'Max (1, Ceiling_Div (H.Width, 8)) else MCUs_Across (H) * H.H (C))
   with Pre => Valid (H) and then C <= H.Components, Post => Blocks_Across'Result <= 4 * Max_Side;
   function Blocks_Down (H : Header; C : Positive) return Positive is
     (if H.Components = 1 then Natural'Max (1, Ceiling_Div (H.Height, 8)) else MCUs_Down (H) * H.V (C))
   with Pre => Valid (H) and then C <= H.Components, Post => Blocks_Down'Result <= 4 * Max_Side;

   function Coefficient_Count (H : Header) return Natural is
      Total : Wide := 0;
   begin
      for C in 1 .. H.Components loop
         pragma Loop_Invariant (Total in 0 .. Wide (C - 1) * 64 * (4 * Max_Side)**2);
         --  Each side is padded by less than 32 samples.
         Total := Total + 64 * Wide (Blocks_Across (H, C)) * Wide (Blocks_Down (H, C));
      end loop;
      return (if Total in 1 .. Wide (H.Components) * 4 * (Max_Pixels + 2**22) then Natural (Total) else 1);
   end Coefficient_Count;

   ------------------------------------------------------------------------
   --  Markers and segments
   ------------------------------------------------------------------------

   type Quant_Set is array (0 .. 3) of Quant_Table;
   type Flags is array (0 .. 3) of Boolean;
   --  Arithmetic coding's conditioning (DAC), for tables 0 .. 3.
   type DC_Bounds is array (0 .. 3) of Natural range 0 .. 15;
   type AC_Bounds is array (0 .. 3) of Natural range 0 .. 255;

   --  The parser's state between segments.
   type Tables is record
      Quant         : Quant_Set := [others => [others => 0]];
      Quant_Defined : Flags := [others => False];
      DC, AC        : Huffman_Set;
      Restart       : Natural := 0;
      Adobe         : Boolean := False;
      Transform     : Natural := 1;
      JFIF          : Boolean := False;
      DC_L          : DC_Bounds := [others => 0];   --  T.81's defaults, as libjpeg's get_soi sets them
      DC_U          : DC_Bounds := [others => 1];
      AC_K          : AC_Bounds := [others => 5];
   end record;

   procedure Build_Huffman (T : out Huffman; Counts : Code_Counts; Total : Natural; Ok : out Boolean)
   with Pre => Total <= 256 and then (for all L in Counts'Range => Counts (L) <= 256)
   is
      Code : Natural := 0;
      K    : Natural := 0;
   begin
      T := (others => <>);
      Ok := True;
      for L in 1 .. 16 loop
         pragma Loop_Invariant (K <= 256 * (L - 1) and then Code < 2**(L - 1) * 2 + 1);
         T.Val_Ptr (L) := K;
         T.Min_Code (L) := Code;
         Code := Code + Counts (L);
         K := K + Counts (L);
         --  A code of all ones is reserved: the codes of a length must not fill it.
         if Code >= 2**L then
            Ok := False;
            return;
         end if;
         T.Max_Code (L) := (if Counts (L) = 0 then -1 else Code - 1);
         Code := Code * 2;
      end loop;
      T.Max_Code (17) := Integer'Last;   --  past the end: no longer code
      T.Count := Total;
      T.Defined := True;
   end Build_Huffman;

   --  The segments up to and including the frame header, or a whole file's
   --  tables between scans: Read reads one segment at Pos (its marker
   --  already read) and moves Pos past it.
   procedure Segment
     (Data   : Byte_Array;
      Marker : Byte;
      Pos    : in out Natural;
      T      : in out Tables;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1,
        Post => Pos >= Data'First and then Pos <= Data'Last + 1 and then (if Result = Ok then Pos > Pos'Old)
   is
      Len  : Natural;
      Stop : Natural;   --  the segment's last byte
      P    : Natural;
   begin
      if Pos + 1 > Data'Last then
         Result := Truncated;
         return;
      end if;
      Len := Big_Endian_16 (Data, Pos);
      if Len < 2 then
         Result := Malformed;
         return;
      elsif Len - 1 > Data'Last - Pos then
         Result := Truncated;
         return;
      end if;
      Stop := Pos + Len - 1;
      P := Pos + 2;
      Result := Ok;

      case Marker is
         when 16#DB# =>   --  DQT: quantisation tables
            while P <= Stop loop
               pragma Loop_Invariant (P >= Pos + 2 and then Stop <= Data'Last and then Result = Ok);
               pragma Loop_Variant (Increases => P);
               declare
                  Precision : constant Natural := Natural (Data (P)) / 16;
                  Id        : constant Natural := Natural (Data (P)) mod 16;
                  Size      : constant Natural := (if Precision = 0 then 64 else 128);
               begin
                  if Precision > 1 or else Id > 3 then
                     Result := Malformed;
                     return;
                  elsif Size > Stop - P then
                     Result := Malformed;
                     return;
                  end if;
                  for K in 0 .. 63 loop
                     T.Quant (Id) (Natural_Order (K)) :=
                       (if Precision = 0 then Natural (Data (P + 1 + K))
                        else Big_Endian_16 (Data, P + 1 + 2 * K));
                  end loop;
                  T.Quant_Defined (Id) := True;
                  P := P + 1 + Size;
               end;
            end loop;

         when 16#C4# =>   --  DHT: Huffman tables
            while P <= Stop loop
               pragma Loop_Invariant (P >= Pos + 2 and then Stop <= Data'Last and then Result = Ok);
               pragma Loop_Variant (Increases => P);
               if 16 > Stop - P then
                  Result := Malformed;
                  return;
               end if;
               declare
                  Class  : constant Natural := Natural (Data (P)) / 16;
                  Id     : constant Natural := Natural (Data (P)) mod 16;
                  Counts : Code_Counts := [others => 0];
                  Total  : Natural := 0;
                  Table  : Huffman;
                  Built  : Boolean;
               begin
                  for L in 1 .. 16 loop
                     pragma Loop_Invariant (Total <= 255 * (L - 1));
                     Counts (L) := Natural (Data (P + L));
                     Total := Total + Counts (L);
                  end loop;
                  if Class > 1 or else Id > 3 or else Total > 256 or else Total > Stop - P - 16 then
                     Result := Malformed;
                     return;
                  end if;
                  Build_Huffman (Table, Counts, Total, Built);
                  if not Built then
                     Result := Malformed;
                     return;
                  end if;
                  for K in 0 .. Total - 1 loop
                     Table.Values (K) := Natural (Data (P + 17 + K));
                  end loop;
                  if Class = 0 then
                     T.DC (Id) := Table;
                  else
                     T.AC (Id) := Table;
                  end if;
                  P := P + 17 + Total;
               end;
            end loop;

         when 16#CC# =>   --  DAC: arithmetic conditioning, as jdmarker.c get_dac reads it
            if Len mod 2 /= 0 then
               Result := Malformed;
               return;
            end if;
            while P < Stop loop
               pragma Loop_Invariant (P >= Pos + 2 and then Stop <= Data'Last and then Result = Ok);
               pragma Loop_Variant (Increases => P);
               declare
                  Index : constant Natural := Natural (Data (P));
                  Val   : constant Natural := Natural (Data (P + 1));
               begin
                  if Index >= 32 then
                     Result := Malformed;
                     return;
                  elsif Index >= 16 then
                     if Index <= 19 then   --  the tables past 3 are never selected here
                        T.AC_K (Index - 16) := Val;
                     end if;
                  elsif Val mod 16 > Val / 16 then
                     Result := Malformed;   --  L above U
                     return;
                  elsif Index <= 3 then
                     T.DC_L (Index) := Val mod 16;
                     T.DC_U (Index) := Val / 16;
                  end if;
               end;
               P := P + 2;
            end loop;

         when 16#DD# =>   --  DRI: the restart interval
            if Len /= 4 then
               Result := Malformed;
               return;
            end if;
            T.Restart := Big_Endian_16 (Data, P);

         when 16#E0# =>   --  APP0: JFIF
            if Len >= 7 and then Data (P) = 74 and then Data (P + 1) = 70 and then Data (P + 2) = 73
              and then Data (P + 3) = 70 and then Data (P + 4) = 0
            then
               T.JFIF := True;
            end if;

         when 16#EE# =>   --  APP14: Adobe, and its colour transform
            if Len >= 14 and then Data (P) = 65 and then Data (P + 1) = 100 and then Data (P + 2) = 111
              and then Data (P + 3) = 98 and then Data (P + 4) = 101
            then
               T.Adobe := True;
               T.Transform := Natural (Data (P + 11));
            end if;

         when others =>
            null;   --  APPn, COM and the rest are skipped
      end case;
      Pos := Stop + 1;
   end Segment;

   --  The next marker at or after Pos: fill bytes (FF FF ...) are skipped.
   --  Bytes before it are garbage, which libjpeg skips too.
   procedure Next_Marker (Data : Byte_Array; Pos : in out Natural; Marker : out Byte; Found : out Boolean)
   with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1,
        Post => Pos >= Data'First and then Pos <= Data'Last + 1 and then (if Found then Pos > Pos'Old)
   is
   begin
      Marker := 0;
      Found := False;
      while Pos < Data'Last loop
         pragma Loop_Invariant (Pos >= Data'First and then Pos < Data'Last and then Pos >= Pos'Loop_Entry);
         pragma Loop_Variant (Increases => Pos);
         if Data (Pos) = 16#FF# and then Data (Pos + 1) /= 0 and then Data (Pos + 1) /= 16#FF# then
            Marker := Data (Pos + 1);
            Pos := Pos + 2;
            Found := True;
            return;
         end if;
         Pos := Pos + 1;
      end loop;
   end Next_Marker;

   --  The frame header (SOF0, 1 or 2) at Pos.
   procedure Frame
     (Data   : Byte_Array;
      Marker : Byte;
      Pos    : in out Natural;
      H      : out Header;
      C      : out Component_Array;
      Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1,
        Post => Pos >= Data'First and then Pos <= Data'Last + 1
                and then (if Result = Ok then Valid (H))
   is
      Len, N : Natural;
   begin
      H := (others => <>);
      C := [others => (others => <>)];
      if Pos + 7 > Data'Last then
         Result := Truncated;
         return;
      end if;
      Len := Big_Endian_16 (Data, Pos);
      N := Natural (Data (Pos + 7));
      if Len /= 8 + 3 * N or else N = 0 then
         Result := Malformed;
         return;
      elsif Len - 1 > Data'Last - Pos then
         Result := Truncated;
         return;
      elsif Data (Pos + 2) /= 8 and then Data (Pos + 2) /= 12 then
         Result := Unsupported;   --  other precisions are lossless JPEG's
         return;
      elsif Data (Pos + 2) = 12 and then N = 4 then
         Result := Unsupported;   --  12-bit CMYK, which no reference decodes to RGB
         return;
      elsif N not in 1 | 3 | 4 then
         Result := Unsupported;   --  two components, or more than four
         return;
      end if;
      declare
         Height : constant Natural := Big_Endian_16 (Data, Pos + 3);
         Width  : constant Natural := Big_Endian_16 (Data, Pos + 5);
      begin
         if Height = 0 then
            Result := Unsupported;   --  a height given later, by DNL
            return;
         elsif Width = 0 then
            Result := Malformed;
            return;
         elsif Wide (Width) * Wide (Height) > Max_Pixels then
            Result := Too_Large;
            return;
         end if;
         H.Width := Width;
         H.Height := Height;
      end;
      H.Components := N;
      H.Precision := Natural (Data (Pos + 2));
      H.Progressive := Marker = 16#C2# or else Marker = 16#CA#;
      H.Arithmetic := Marker = 16#C9# or else Marker = 16#CA#;
      for K in 1 .. N loop
         declare
            P       : constant Natural := Pos + 8 + 3 * (K - 1);
            Factors : constant Natural := Natural (Data (P + 1));
            Q       : constant Natural := Natural (Data (P + 2));
         begin
            if Factors / 16 not in Sampling or else Factors mod 16 not in Sampling or else Q > 3 then
               Result := Malformed;
               return;
            end if;
            C (K).Id := Data (P);
            C (K).H := Factors / 16;
            C (K).V := Factors mod 16;
            C (K).Quant := Q;
            H.H (K) := Factors / 16;
            H.V (K) := Factors mod 16;
         end;
      end loop;
      if N = 1 then
         H.H (1) := 1;   --  one component is never subsampled
         H.V (1) := 1;
         C (1).H := 1;
         C (1).V := 1;
      end if;
      --  libjpeg's upsamplers need whole ratios.
      for K in 1 .. N loop
         if Max_H (H) mod H.H (K) /= 0 or else Max_V (H) mod H.V (K) /= 0 then
            Result := Unsupported;
            return;
         end if;
      end loop;
      Pos := Pos + Len;
      Result := Ok;
   end Frame;

   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status) is
      Pos    : Natural;
      Marker : Byte;
      Found  : Boolean;
      T      : Tables;
      C      : Component_Array;
   begin
      H := (others => <>);
      if Data'Length < 4 then
         Result := Truncated;
         return;
      elsif Data (Data'First) /= 16#FF# or else Data (Data'First + 1) /= 16#D8# then
         Result := Malformed;
         return;
      end if;
      Pos := Data'First + 2;
      loop
         pragma Loop_Invariant (Pos >= Data'First and then Pos <= Data'Last + 1);
         pragma Loop_Variant (Increases => Pos);
         Next_Marker (Data, Pos, Marker, Found);
         if not Found then
            Result := Truncated;
            return;
         end if;
         case Marker is
            when 16#C0# | 16#C1# | 16#C2# | 16#C9# | 16#CA# =>
               Frame (Data, Marker, Pos, H, C, Result);
               if Result /= Ok then
                  H := (others => <>);
               end if;
               return;
            when 16#C3# | 16#C5# .. 16#C7# | 16#CB# | 16#CD# .. 16#CF# =>
               Result := Unsupported;   --  lossless or hierarchical
               return;
            when 16#D8# | 16#D9# | 16#DA# | 16#D0# .. 16#D7# | 16#01# =>
               Result := Malformed;     --  before any frame
               return;
            when others =>
               Segment (Data, Marker, Pos, T, Result);
               if Result /= Ok then
                  return;
               end if;
         end case;
      end loop;
   end Read_Header;

   ------------------------------------------------------------------------
   --  Entropy-coded data
   ------------------------------------------------------------------------

   --  Bits are read high first. At a marker the reader stops and gives
   --  zeros, as libjpeg does; Marker_At says where it is.
   type Bit_Reader is record
      Pos       : Natural := 0;
      Acc       : Unsigned_64 := 0;
      Count     : Natural := 0;   --  bits in Acc, the newest lowest
      Marker_At : Integer := -1;  --  the FF of the marker that stopped it
      Ended     : Boolean := False;   --  the data ran out
   end record;

   function Reader_Valid (Data : Byte_Array; R : Bit_Reader) return Boolean is
     (R.Pos >= Data'First and then R.Pos - 1 <= Data'Last and then R.Count <= 32
      and then (R.Marker_At = -1 or else R.Marker_At in Data'First .. Data'Last));

   procedure Fill (Data : Byte_Array; R : in out Bit_Reader)
   with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R) and then R.Count <= 24,
        Post => Reader_Valid (Data, R) and then R.Count = R.Count'Old + 8
   is
      B : Byte := 0;
   begin
      if R.Marker_At < 0 then
         if R.Pos > Data'Last then
            R.Ended := True;
         elsif Data (R.Pos) /= 16#FF# then
            B := Data (R.Pos);
            R.Pos := R.Pos + 1;
         elsif R.Pos = Data'Last then
            R.Ended := True;
         elsif Data (R.Pos + 1) = 0 then
            B := 16#FF#;   --  a stuffed byte
            R.Pos := R.Pos + 2;
         else
            R.Marker_At := R.Pos;
         end if;
      end if;
      R.Acc := Shift_Left (R.Acc, 8) or Unsigned_64 (B);
      R.Count := R.Count + 8;
   end Fill;

   procedure Get_Bits (Data : Byte_Array; R : in out Bit_Reader; N : Natural; V : out Natural)
   with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R) and then N <= 16,
        Post => Reader_Valid (Data, R) and then V < Powers (N)
   is
   begin
      while R.Count < N loop
         pragma Loop_Invariant (Reader_Valid (Data, R) and then R.Count < N);
         pragma Loop_Variant (Increases => R.Count);
         Fill (Data, R);
      end loop;
      V := Natural (Shift_Right (R.Acc, R.Count - N) mod Unsigned_64 (Powers (N)));   --  its low N bits
      R.Count := R.Count - N;
      R.Acc := R.Acc and (Shift_Left (1, R.Count) - 1);
   end Get_Bits;

   --  The next value in T's code, or -1 for a code T does not have.
   procedure Decode_Huffman (Data : Byte_Array; R : in out Bit_Reader; T : Huffman; V : out Integer)
   with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R),
        Post => Reader_Valid (Data, R) and then V in -1 .. 255
   is
      Code, Bit : Natural;
   begin
      V := -1;
      Get_Bits (Data, R, 1, Code);
      for L in 1 .. 16 loop
         pragma Loop_Invariant (Reader_Valid (Data, R) and then Code <= 2**22);
         if Code <= T.Max_Code (L) then
            declare
               Index : constant Wide := Wide (T.Val_Ptr (L)) + Wide (Code) - Wide (T.Min_Code (L));
            begin
               if Index in 0 .. 255 and then Index < Wide (T.Count) then
                  V := T.Values (Natural (Index));
               end if;
            end;
            return;
         elsif L < 16 then
            Get_Bits (Data, R, 1, Bit);
            Code := Natural'Min (Code, 2**20) * 2 + Bit;   --  a code is never past 16 bits
         end if;
      end loop;
   end Decode_Huffman;

   --  RECEIVE and EXTEND: S bits as a signed magnitude.
   function Extend (V, S : Natural) return Integer is
     (if S = 0 then 0 elsif V < Powers (S - 1) then V - Powers (S) + 1 else V)
   with Pre => S <= 16 and then V < Powers (S);

   --  A sum or shift stored as a 16-bit coefficient, wrapping as C's cast does.
   function Wrap (X : Wide) return Coefficient is
     (Coefficient ((X + 32_768) mod 65_536 - 32_768))
   with Pre => X in -2**62 .. 2**62;

   --  A coefficient's 16 bits, as C's & and | see a negative number.
   function Bits_Of (X : Coefficient) return Unsigned_16 is (Unsigned_16 (Wide (X) mod 65_536));
   function From_Bits (U : Unsigned_16) return Coefficient is (Wrap (Wide (U)));

   ------------------------------------------------------------------------
   --  Arithmetic-coded data: libjpeg's jdarith.c (T.81 Annex D), exactly
   ------------------------------------------------------------------------

   --  Table D.2 as libjpeg's jaricom.c packs it: each state's Qe, the next
   --  state after a less or a more probable symbol, and whether the less
   --  probable one switches which is which. Every next state is in
   --  0 .. 113, so 114 .. 127 are never reached; they repeat 113.
   subtype Arith_State is Natural range 0 .. 127;
   type Qe_Entry is record
      Qe         : Natural range 1 .. 16#5B12#;   --  always below 16#8000#, the least A
      Next_LPS   : Natural range 0 .. 113;
      Next_MPS   : Natural range 0 .. 113;
      Switch_MPS : Natural range 0 .. 1;
   end record;
   Qe_Table : constant array (Arith_State) of Qe_Entry :=
     [
      (23069, 1, 1, 1), (9606, 14, 2, 0), (4372, 16, 3, 0), (2059, 18, 4, 0),
      (984, 20, 5, 0), (474, 23, 6, 0), (229, 25, 7, 0), (111, 28, 8, 0),
      (54, 30, 9, 0), (26, 33, 10, 0), (13, 35, 11, 0), (6, 9, 12, 0),
      (3, 10, 13, 0), (1, 12, 13, 0), (23167, 15, 15, 1), (16165, 36, 16, 0),
      (11506, 38, 17, 0), (8316, 39, 18, 0), (6073, 40, 19, 0), (4482, 42, 20, 0),
      (3311, 43, 21, 0), (2465, 45, 22, 0), (1839, 46, 23, 0), (1372, 48, 24, 0),
      (1030, 49, 25, 0), (771, 51, 26, 0), (576, 52, 27, 0), (433, 54, 28, 0),
      (324, 56, 29, 0), (245, 57, 30, 0), (183, 59, 31, 0), (138, 60, 32, 0),
      (104, 62, 33, 0), (78, 63, 34, 0), (59, 32, 35, 0), (44, 33, 9, 0),
      (23265, 37, 37, 1), (18508, 64, 38, 0), (14861, 65, 39, 0), (12017, 67, 40, 0),
      (9759, 68, 41, 0), (7987, 69, 42, 0), (6568, 70, 43, 0), (5400, 72, 44, 0),
      (4471, 73, 45, 0), (3700, 74, 46, 0), (3067, 75, 47, 0), (2552, 77, 48, 0),
      (2145, 78, 49, 0), (1798, 79, 50, 0), (1485, 48, 51, 0), (1246, 50, 52, 0),
      (1039, 50, 53, 0), (867, 51, 54, 0), (724, 52, 55, 0), (604, 53, 56, 0),
      (504, 54, 57, 0), (420, 55, 58, 0), (352, 56, 59, 0), (293, 57, 60, 0),
      (246, 58, 61, 0), (203, 59, 62, 0), (171, 61, 63, 0), (143, 61, 32, 0),
      (23314, 65, 65, 1), (19716, 80, 66, 0), (16684, 81, 67, 0), (14296, 82, 68, 0),
      (12264, 83, 69, 0), (10556, 84, 70, 0), (9081, 86, 71, 0), (7903, 87, 72, 0),
      (6825, 87, 73, 0), (5966, 72, 74, 0), (5156, 72, 75, 0), (4508, 74, 76, 0),
      (3947, 74, 77, 0), (3409, 75, 78, 0), (2998, 77, 79, 0), (2624, 77, 48, 0),
      (22578, 80, 81, 1), (19740, 88, 82, 0), (17294, 89, 83, 0), (15325, 90, 84, 0),
      (13550, 91, 85, 0), (11950, 92, 86, 0), (10650, 93, 87, 0), (9494, 86, 71, 0),
      (21872, 88, 89, 1), (19625, 95, 90, 0), (17625, 96, 91, 0), (15906, 97, 92, 0),
      (14372, 99, 93, 0), (12980, 99, 94, 0), (11799, 93, 86, 0), (22184, 95, 96, 1),
      (20294, 101, 97, 0), (18405, 102, 98, 0), (16847, 103, 99, 0), (15421, 104, 100, 0),
      (14174, 99, 93, 0), (21041, 105, 102, 0), (19471, 106, 103, 0), (17977, 107, 104, 0),
      (16734, 103, 99, 0), (22055, 105, 106, 1), (20711, 108, 107, 0), (19333, 109, 103, 0),
      (21911, 110, 109, 0), (20559, 111, 107, 0), (23056, 110, 111, 1), (21794, 112, 109, 0),
      (23019, 112, 111, 1), (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0),
      (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0),
      (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0),
      (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0), (23069, 113, 113, 0)];

   --  The decoder's registers (T.81 D.2): C, A and the bits left in CT.
   --  It reads bytes as libjpeg's get_byte does: FF fill swallowed, FF 00
   --  a data FF, and at a marker zeros from then on.
   type Arith_Reader is record
      Pos       : Natural := 0;
      Marker_At : Integer := -1;          --  the FF of the marker that stopped it
      Ended     : Boolean := False;       --  the data ran out
      Broken    : Boolean := False;       --  a value too long: the file is corrupt
      C         : Unsigned_64 := 0;
      A         : Natural range 0 .. 16#10000# := 0;
      CT        : Integer range -17 .. 8 := -16;   --  -16: two bytes still to read
   end record;

   --  Where it reads, whatever CT is.
   function Arith_Place (Data : Byte_Array; R : Arith_Reader) return Boolean is
     (R.Pos >= Data'First and then R.Pos - 1 <= Data'Last
      and then (R.Marker_At = -1 or else R.Marker_At in Data'First .. Data'Last));

   function Arith_Valid (Data : Byte_Array; R : Arith_Reader) return Boolean is
     (Arith_Place (Data, R) and then R.CT in -16 .. 7);

   procedure Arith_Byte (Data : Byte_Array; R : in out Arith_Reader; V : out Natural)
   with Pre  => Data'Last <= Max_Input and then Arith_Place (Data, R),
        Post => Arith_Place (Data, R) and then V <= 255 and then R.CT = R.CT'Old and then R.A = R.A'Old
   is
   begin
      V := 0;
      if R.Marker_At >= 0 then
         return;
      elsif R.Pos > Data'Last then
         R.Ended := True;
         return;
      end if;
      V := Natural (Data (R.Pos));
      R.Pos := R.Pos + 1;
      if V = 16#FF# then
         while R.Pos <= Data'Last and then Data (R.Pos) = 16#FF# loop
            pragma Loop_Invariant (R.Pos >= Data'First + 1 and then R.Pos <= Data'Last
                                   and then Arith_Place (Data, R) and then R.CT = R.CT'Loop_Entry);
            pragma Loop_Variant (Increases => R.Pos);
            R.Pos := R.Pos + 1;
         end loop;
         if R.Pos > Data'Last then
            R.Ended := True;
            V := 0;
         elsif Data (R.Pos) = 0 then
            R.Pos := R.Pos + 1;   --  a stuffed zero: the byte was FF
         else
            R.Marker_At := R.Pos - 1;
            V := 0;
         end if;
      end if;
   end Arith_Byte;

   --  One binary decision with the statistics bin St (bit 7 the more
   --  probable symbol, the rest its state): jdarith.c arith_decode.
   procedure Arith_Decode (Data : Byte_Array; R : in out Arith_Reader; St : in out Byte; Bit : out Natural)
   with Pre  => Data'Last <= Max_Input and then Arith_Valid (Data, R),
        Post => Arith_Valid (Data, R) and then Bit <= 1
   is
      V      : Natural;
      MPS    : Natural range 0 .. 1;
      E      : Qe_Entry;
      Temp   : Unsigned_64;
      Swap   : Boolean := False;
   begin
      Bit := 0;
      --  Renormalisation and input (D.2.6): A doubles each round, and it is
      --  0 only at the start, when two bytes make it 16#8000#; 17 rounds
      --  are always enough.
      for Round in 1 .. 40 loop
         pragma Loop_Invariant (Arith_Valid (Data, R));
         exit when R.A >= 16#8000#;
         R.CT := R.CT - 1;
         if R.CT < 0 then
            Arith_Byte (Data, R, V);
            R.C := Shift_Left (R.C, 8) or Unsigned_64 (V);
            R.CT := R.CT + 8;
            if R.CT < 0 then
               R.CT := R.CT + 1;
               if R.CT = 0 then
                  R.A := 16#8000#;
               end if;
            end if;
         end if;
         R.A := R.A * 2;
      end loop;
      if R.A < 16#8000# or else R.CT < 0 then
         R.Broken := True;   --  cannot be
         return;
      end if;

      MPS := Natural (St) / 128;
      E := Qe_Table (Natural (St) mod 128);
      --  Decoding and estimation (D.2.4, D.2.5).
      R.A := R.A - E.Qe;
      Temp := Shift_Left (Unsigned_64 (R.A), R.CT);
      if R.C >= Temp then
         R.C := R.C - Temp;
         if R.A < E.Qe then
            St := Byte (MPS * 128 + E.Next_MPS);
         else
            St := Byte ((if MPS /= E.Switch_MPS then 128 else 0) + E.Next_LPS);
            Swap := True;
         end if;
         R.A := E.Qe;
      elsif R.A < 16#8000# then
         if R.A < E.Qe then
            St := Byte ((if MPS /= E.Switch_MPS then 128 else 0) + E.Next_LPS);
            Swap := True;
         else
            St := Byte (MPS * 128 + E.Next_MPS);
         end if;
      end if;
      Bit := (if Swap then 1 - MPS else MPS);
   end Arith_Decode;

   type DC_Stats is array (0 .. 63) of Byte;
   type AC_Stats is array (0 .. 255) of Byte;
   type DC_Stat_Set is array (0 .. 3) of DC_Stats;
   type AC_Stat_Set is array (0 .. 3) of AC_Stats;

   ------------------------------------------------------------------------
   --  The inverse transform: libjpeg's jidctint.c (islow), exactly.
   ------------------------------------------------------------------------

   Const_Bits : constant := 13;

   F_0_298631336 : constant := 2446;
   F_0_390180644 : constant := 3196;
   F_0_541196100 : constant := 4433;
   F_0_765366865 : constant := 6270;
   F_0_899976223 : constant := 7373;
   F_1_175875602 : constant := 9633;
   F_1_501321110 : constant := 12299;
   F_1_847759065 : constant := 15137;
   F_1_961570560 : constant := 16069;
   F_2_053119869 : constant := 16819;
   F_2_562915447 : constant := 20995;
   F_3_072711026 : constant := 25172;

   --  Arithmetic right shift with rounding (libjpeg's DESCALE): X / D rounded,
   --  halves up, as floor ((X + D/2) / D). D is a power of two.
   function Descale (X : Wide; D : Wide) return Wide is
     ((X + D / 2 - (X + D / 2) mod D) / D)
   with Pre => D in 2 .. 2**20 and then X in -2**60 .. 2**60;

   --  The post-IDCT range limit: the low 10 bits (14 for 12-bit samples)
   --  as a signed number, plus the centre, clamped (libjpeg's
   --  sample_range_limit table and RANGE_MASK).
   function Limit (X : Wide; Twelve : Boolean) return Sample_Value is
     (if Twelve then
        (declare
           M : constant Wide := X mod 16_384;
           S : constant Wide := (if M >= 8_192 then M - 16_384 else M) + 2_048;
         begin
           (if S < 0 then 0 elsif S > 4_095 then 4_095 else Sample_Value (S)))
      else
        (declare
           M : constant Wide := X mod 1024;
           S : constant Wide := (if M >= 512 then M - 1024 else M) + 128;
         begin
           (if S < 0 then 0 elsif S > 255 then 255 else Sample_Value (S))));

   subtype Work is Wide range -2**40 .. 2**40;
   type Work_Block is array (0 .. 63) of Work;
   type Sample_Block is array (0 .. 63) of Sample_Value;

   --  Twelve: libjpeg-turbo's 12-bit build of the same, which keeps one
   --  bit less in pass 1 (PASS1_BITS 1, not 2).
   procedure IDCT
     (Coef : Coefficient_Array; First : Natural; Q : Quant_Table; Twelve : Boolean; Out_Block : out Sample_Block)
   with Pre => First <= Natural'Last - 64 and then First >= Coef'First and then First + 63 <= Coef'Last
   is
      --  Pass1_Bits is 1 for twelve bits, 2 for eight; the scales below
      --  are written out from it.
      Pass1_Scale : constant Wide := (if Twelve then 2**12 else 2**11);    --  2**(Const_Bits - Pass1_Bits)
      DC_Scale    : constant Wide := (if Twelve then 2**4 else 2**5);      --  2**(Pass1_Bits + 3)
      Pass2_Scale : constant Wide := (if Twelve then 2**17 else 2**18);    --  2**(Const_Bits + Pass1_Bits + 3)
      WS : Work_Block := [others => 0];

      function DQ (K : Natural) return Wide is (Wide (Coef (First + K)) * Wide (Q (K)))
      with Pre  => K <= 63 and then First <= Natural'Last - 64 and then First >= Coef'First
                   and then First + 63 <= Coef'Last,
           Post => DQ'Result in -2**31 .. 2**31;
   begin
      Out_Block := [others => 0];
      --  Pass 1: columns, from the coefficients into WS, scaled up by Pass1_Bits.
      for Col in 0 .. 7 loop
         if Coef (First + 8 + Col) = 0 and then Coef (First + 16 + Col) = 0 and then Coef (First + 24 + Col) = 0
           and then Coef (First + 32 + Col) = 0 and then Coef (First + 40 + Col) = 0
           and then Coef (First + 48 + Col) = 0 and then Coef (First + 56 + Col) = 0
         then
            declare
               DC : constant Wide := (if Twelve then DQ (Col) * 2 else DQ (Col) * 4);   --  * 2**Pass1_Bits
            begin
               for Row in 0 .. 7 loop
                  WS (8 * Row + Col) := DC;
               end loop;
            end;
         else
            declare
               Z1, Z2, Z3, Z4, Z5, T0, T1, T2, T3, T10, T11, T12, T13 : Wide;
            begin
               Z2 := DQ (16 + Col);
               Z3 := DQ (48 + Col);
               Z1 := (Z2 + Z3) * F_0_541196100;
               T2 := Z1 + Z3 * (-F_1_847759065);
               T3 := Z1 + Z2 * F_0_765366865;
               Z2 := DQ (Col);
               Z3 := DQ (32 + Col);
               T0 := (Z2 + Z3) * 2**Const_Bits;
               T1 := (Z2 - Z3) * 2**Const_Bits;
               T10 := T0 + T3;
               T13 := T0 - T3;
               T11 := T1 + T2;
               T12 := T1 - T2;

               T0 := DQ (56 + Col);
               T1 := DQ (40 + Col);
               T2 := DQ (24 + Col);
               T3 := DQ (8 + Col);
               Z1 := T0 + T3;
               Z2 := T1 + T2;
               Z3 := T0 + T2;
               Z4 := T1 + T3;
               Z5 := (Z3 + Z4) * F_1_175875602;
               T0 := T0 * F_0_298631336;
               T1 := T1 * F_2_053119869;
               T2 := T2 * F_3_072711026;
               T3 := T3 * F_1_501321110;
               Z1 := Z1 * (-F_0_899976223);
               Z2 := Z2 * (-F_2_562915447);
               Z3 := Z3 * (-F_1_961570560) + Z5;
               Z4 := Z4 * (-F_0_390180644) + Z5;
               T0 := T0 + Z1 + Z3;
               T1 := T1 + Z2 + Z4;
               T2 := T2 + Z2 + Z3;
               T3 := T3 + Z1 + Z4;

               WS (Col)      := Descale (T10 + T3, Pass1_Scale);
               WS (56 + Col) := Descale (T10 - T3, Pass1_Scale);
               WS (8 + Col)  := Descale (T11 + T2, Pass1_Scale);
               WS (48 + Col) := Descale (T11 - T2, Pass1_Scale);
               WS (16 + Col) := Descale (T12 + T1, Pass1_Scale);
               WS (40 + Col) := Descale (T12 - T1, Pass1_Scale);
               WS (24 + Col) := Descale (T13 + T0, Pass1_Scale);
               WS (32 + Col) := Descale (T13 - T0, Pass1_Scale);
            end;
         end if;
      end loop;

      --  Pass 2: rows, from WS to samples, scaled down by Pass1_Bits + 3.
      for Row in 0 .. 7 loop
         declare
            W : constant Natural := 8 * Row;
         begin
            if WS (W + 1) = 0 and then WS (W + 2) = 0 and then WS (W + 3) = 0 and then WS (W + 4) = 0
              and then WS (W + 5) = 0 and then WS (W + 6) = 0 and then WS (W + 7) = 0
            then
               declare
                  DC : constant Sample_Value := Limit (Descale (WS (W), DC_Scale), Twelve);
               begin
                  for Col in 0 .. 7 loop
                     Out_Block (W + Col) := DC;
                  end loop;
               end;
            else
               declare
                  Z1, Z2, Z3, Z4, Z5, T0, T1, T2, T3, T10, T11, T12, T13 : Wide;
                  S : constant Wide := Pass2_Scale;
               begin
                  Z2 := WS (W + 2);
                  Z3 := WS (W + 6);
                  Z1 := (Z2 + Z3) * F_0_541196100;
                  T2 := Z1 + Z3 * (-F_1_847759065);
                  T3 := Z1 + Z2 * F_0_765366865;
                  T0 := (WS (W) + WS (W + 4)) * 2**Const_Bits;
                  T1 := (WS (W) - WS (W + 4)) * 2**Const_Bits;
                  T10 := T0 + T3;
                  T13 := T0 - T3;
                  T11 := T1 + T2;
                  T12 := T1 - T2;

                  T0 := WS (W + 7);
                  T1 := WS (W + 5);
                  T2 := WS (W + 3);
                  T3 := WS (W + 1);
                  Z1 := T0 + T3;
                  Z2 := T1 + T2;
                  Z3 := T0 + T2;
                  Z4 := T1 + T3;
                  Z5 := (Z3 + Z4) * F_1_175875602;
                  T0 := T0 * F_0_298631336;
                  T1 := T1 * F_2_053119869;
                  T2 := T2 * F_3_072711026;
                  T3 := T3 * F_1_501321110;
                  Z1 := Z1 * (-F_0_899976223);
                  Z2 := Z2 * (-F_2_562915447);
                  Z3 := Z3 * (-F_1_961570560) + Z5;
                  Z4 := Z4 * (-F_0_390180644) + Z5;
                  T0 := T0 + Z1 + Z3;
                  T1 := T1 + Z2 + Z4;
                  T2 := T2 + Z2 + Z3;
                  T3 := T3 + Z1 + Z4;

                  Out_Block (W)     := Limit (Descale (T10 + T3, S), Twelve);
                  Out_Block (W + 7) := Limit (Descale (T10 - T3, S), Twelve);
                  Out_Block (W + 1) := Limit (Descale (T11 + T2, S), Twelve);
                  Out_Block (W + 6) := Limit (Descale (T11 - T2, S), Twelve);
                  Out_Block (W + 2) := Limit (Descale (T12 + T1, S), Twelve);
                  Out_Block (W + 5) := Limit (Descale (T12 - T1, S), Twelve);
                  Out_Block (W + 3) := Limit (Descale (T13 + T0, S), Twelve);
                  Out_Block (W + 4) := Limit (Descale (T13 - T0, S), Twelve);
               end;
            end if;
         end;
      end loop;
   end IDCT;

   ------------------------------------------------------------------------
   --  Colour: libjpeg's jdcolor.c tables, as arithmetic.
   ------------------------------------------------------------------------

   function Clamp (X : Wide) return Byte is (if X < 0 then 0 elsif X > 255 then 255 else Byte (X));
   function Clamp_To (X : Wide; Max : Sample_Value) return Sample_Value is
     (if X < 0 then 0 elsif X > Wide (Max) then Max else Sample_Value (X));

   --  RIGHT_SHIFT by 16, rounding down as an arithmetic shift does.
   function Shift_16 (X : Wide) return Wide is
     (if X >= 0 then X / 65_536 else -((-X + 65_535) / 65_536))
   with Pre => X in -2**40 .. 2**40;

   --  Twelve: centred on 2048 and limited to 4095, as the 12-bit build's tables are.
   procedure To_RGB (Y, Cb, Cr : Sample_Value; Twelve : Boolean; R, G, B : out Sample_Value) is
      Center : constant Wide := (if Twelve then 2_048 else 128);
      Max    : constant Sample_Value := (if Twelve then 4_095 else 255);
      X_Cb : constant Wide := Wide (Cb) - Center;
      X_Cr : constant Wide := Wide (Cr) - Center;
      Cr_R : constant Wide := Shift_16 (91_881 * X_Cr + 32_768);
      Cb_B : constant Wide := Shift_16 (116_130 * X_Cb + 32_768);
      G_Sum : constant Wide := Shift_16 ((-22_554) * X_Cb + 32_768 + (-46_802) * X_Cr);
   begin
      R := Clamp_To (Wide (Y) + Cr_R, Max);
      G := Clamp_To (Wide (Y) + G_Sum, Max);
      B := Clamp_To (Wide (Y) + Cb_B, Max);
   end To_RGB;

   --  Pillow's MULDIV255: A * B / 255, rounded as its integer arithmetic does.
   function Mul_255 (A, B : Byte) return Wide is
     (declare
        T : constant Wide := Wide (A) * Wide (B) + 128;
      begin
        (T / 256 + T) / 256)
   with Post => Mul_255'Result in 0 .. 255;

   --  Four components (Adobe's polarity) made RGB, as Pillow does: each of
   --  C, M, Y with K, R = K - K * (255 - C) / 255. YCCK is first made CMYK
   --  as libjpeg's ycck_cmyk_convert does: C = 255 - R of the YCbCr.
   procedure CMYK_To_RGB (C1, C2, C3, K : Byte; YCCK : Boolean; R, G, B : out Byte) is
      X1, X2, X3 : Byte;
   begin
      if YCCK then
         declare
            R0, G0, B0 : Sample_Value;
         begin
            To_RGB (Sample_Value (C1), Sample_Value (C2), Sample_Value (C3), False, R0, G0, B0);
            X1 := Byte (255 - Natural'Min (R0, 255));
            X2 := Byte (255 - Natural'Min (G0, 255));
            X3 := Byte (255 - Natural'Min (B0, 255));
         end;
      else
         X1 := C1;
         X2 := C2;
         X3 := C3;
      end if;
      R := Clamp (Wide (K) - Mul_255 (255 - X1, K));
      G := Clamp (Wide (K) - Mul_255 (255 - X2, K));
      B := Clamp (Wide (K) - Mul_255 (255 - X3, K));
   end CMYK_To_RGB;

   ------------------------------------------------------------------------
   --  Decoding the file
   ------------------------------------------------------------------------

   procedure Decode
     (Data         : Byte_Array;
      Coefficients : in out Coefficient_Array;
      Planes       : in out Byte_Array;
      Image        : in out Byte_Array;
      H            : out Header;
      Result       : out Status)
   is
      T      : Tables;
      C      : Component_Array;
      Pos    : Natural;
      Marker : Byte;
      Found  : Boolean;
      Seen_Frame : Boolean := False;
      Seen_Scan  : Boolean := False;
      RGB_Colour : Boolean := False;   --  three components that are already R, G, B
      YCCK       : Boolean := False;   --  four components that are Y, Cb, Cr, K

      --  The coefficients of block (BX, BY) of component K start here
      --  (Natural'Last past the end, which no caller passes).
      function Block_At (K : Component_Index; BX, BY : Block_Number) return Natural is
        (declare
           A : constant Wide := Wide (C (K).Coef_First) + 64 * (Wide (BY) * Wide (C (K).Blocks_W) + Wide (BX));
         begin
           (if A <= Wide (Natural'Last) then Natural (A) else Natural'Last));

      --  One scan, its header at Pos.
      procedure Scan (Result : out Status)
      with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1
                   and then Valid (H),
           Post => Pos >= Data'First and then Pos <= Data'Last + 1
      is
         Len, NS : Natural;
         Order   : array (1 .. Max_Components) of Component_Index := [others => 1];
         SS, SE  : Natural range 0 .. 255;
         AH, AL  : Natural range 0 .. 15;
         R       : Bit_Reader;
         EOB_Run : Natural := 0;
         AR      : Arith_Reader;
         DCS     : DC_Stat_Set := [others => [others => 0]];   --  zeroed for each scan, as start_pass does
         ACS     : AC_Stat_Set := [others => [others => 0]];
         Fixed   : Byte := 113;   --  the fixed-probability bin, which stays 113

         --  Decode one block of component K, arithmetic-coded: jdarith.c's
         --  decode_mcu, decode_mcu_DC_first, _DC_refine, _AC_first and
         --  _AC_refine. A value or a run too long is Malformed, where libjpeg
         --  warns and leaves the rest of the scan at zero.
         procedure Arith_Block (K : Component_Index; First : Natural; Ok : out Status)
         with Pre  => Data'Last <= Max_Input and then Arith_Valid (Data, AR)
                      and then First >= Coefficients'First and then Wide (First) <= Wide (Coefficients'Last) - 63
                      and then First <= Natural'Last - 64,
              Post => Arith_Valid (Data, AR)
         is
            Bit, Sign : Natural := 0;
            M, V      : Integer := 0;
            Idx       : Natural := 0;
            KK        : Natural := 0;

            --  A magnitude's top bit: M is a power of two below 2**15.
            function Is_Power (M : Integer) return Boolean is
              (M in 1 | 2 | 4 | 8 | 16 | 32 | 64 | 128 | 256 | 512 | 1024 | 2048 | 4096 | 8192 | 16#4000#);

            --  A nonzero value (F.21 to F.24): its sign from Sign_Bin, its
            --  magnitude category from the bins at Idx and Big, its bits
            --  from Big + 14. Gives V, or Bad.
            procedure DC_Value (Tbl : Natural; Bad : out Boolean)
            with Pre  => Data'Last <= Max_Input and then Arith_Valid (Data, AR) and then Tbl <= 3
                         and then C (K).DC_Context <= 16,
                 Post => Arith_Valid (Data, AR) and then V in -16#8000# .. 16#8000#
            is
               Ctx : constant Natural := C (K).DC_Context;
            begin
               Bad := False;
               V := 0;
               Arith_Decode (Data, AR, DCS (Tbl) (Ctx), Bit);
               if Bit = 0 then
                  C (K).DC_Context := 0;
                  return;
               end if;
               Arith_Decode (Data, AR, DCS (Tbl) (Ctx + 1), Sign);
               Idx := Ctx + 2 + Sign;
               Arith_Decode (Data, AR, DCS (Tbl) (Idx), Bit);
               M := Bit;
               if M /= 0 then
                  Idx := 20;
                  for Round in 1 .. 15 loop
                     pragma Loop_Invariant (Arith_Valid (Data, AR) and then Idx = 19 + Round
                                            and then M = Powers (Round - 1));
                     Arith_Decode (Data, AR, DCS (Tbl) (Idx), Bit);
                     exit when Bit = 0;
                     M := M * 2;
                     if M = 16#8000# then
                        Bad := True;
                        return;
                     end if;
                     Idx := Idx + 1;
                  end loop;
               end if;
               if M < Powers (T.DC_L (Tbl)) / 2 then
                  C (K).DC_Context := 0;
               elsif M > Powers (T.DC_U (Tbl)) / 2 then
                  C (K).DC_Context := 12 + 4 * Sign;
               else
                  C (K).DC_Context := 4 + 4 * Sign;
               end if;
               pragma Assert (M = 0 or else Is_Power (M));
               V := M;
               Idx := Idx + 14;
               while M > 1 loop
                  --  The bits below the top one: V never reaches the next power.
                  pragma Loop_Invariant (Arith_Valid (Data, AR) and then Is_Power (M) and then M >= 2
                                         and then V >= 0 and then V + M <= 16#8000# and then Idx <= 48);
                  pragma Loop_Variant (Decreases => M);
                  M := M / 2;
                  Arith_Decode (Data, AR, DCS (Tbl) (Idx), Bit);
                  if Bit = 1 then
                     V := V + M;
                  end if;
               end loop;
               pragma Assert (V in 0 .. 16#7FFF#);
               V := (if Sign = 1 then -(V + 1) else V + 1);
            end DC_Value;

            --  AC coefficients From .. To, each times 2**Shift (F.20).
            procedure AC_Values (From, To : Natural; Shift : Natural; Bad : out Boolean)
            with Pre  => Data'Last <= Max_Input and then Arith_Valid (Data, AR)
                         and then From in 1 .. 63 and then To <= 63 and then Shift <= 13
                         and then First >= Coefficients'First and then Wide (First) <= Wide (Coefficients'Last) - 63,
                 Post => Arith_Valid (Data, AR)
            is
               Tbl : constant Natural := C (K).AC_Table;
            begin
               Bad := False;
               KK := From;
               while KK <= To loop
                  pragma Loop_Invariant (Arith_Valid (Data, AR) and then KK in 1 .. 63);
                  pragma Loop_Variant (Increases => KK);
                  Idx := 3 * (KK - 1);
                  Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                  exit when Bit = 1;   --  end of block
                  loop
                     pragma Loop_Invariant (Arith_Valid (Data, AR) and then KK in 1 .. To and then Idx = 3 * (KK - 1)
                                            and then KK >= KK'Loop_Entry);
                     pragma Loop_Variant (Increases => KK);
                     Arith_Decode (Data, AR, ACS (Tbl) (Idx + 1), Bit);
                     exit when Bit = 1;
                     if KK = To then
                        Bad := True;   --  past the last coefficient
                        return;
                     end if;
                     KK := KK + 1;
                     Idx := Idx + 3;
                  end loop;
                  Arith_Decode (Data, AR, Fixed, Sign);
                  Idx := Idx + 2;
                  Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                  M := Bit;
                  if M /= 0 then
                     Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                     if Bit = 1 then
                        M := 2;
                        Idx := (if KK <= T.AC_K (Tbl) then 189 else 217);
                        for Round in 1 .. 14 loop
                           pragma Loop_Invariant (Arith_Valid (Data, AR) and then Idx <= 216 + Round
                                                  and then M = Powers (Round));
                           Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                           exit when Bit = 0;
                           M := M * 2;
                           if M = 16#8000# then
                              Bad := True;
                              return;
                           end if;
                           Idx := Idx + 1;
                        end loop;
                     end if;
                  end if;
                  pragma Assert (M = 0 or else Is_Power (M));
                  V := M;
                  Idx := Idx + 14;
                  while M > 1 loop
                     pragma Loop_Invariant (Arith_Valid (Data, AR) and then Is_Power (M) and then M >= 2
                                            and then V >= 0 and then V + M <= 16#8000# and then Idx <= 244);
                     pragma Loop_Variant (Decreases => M);
                     M := M / 2;
                     Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                     if Bit = 1 then
                        V := V + M;
                     end if;
                  end loop;
                  V := (if Sign = 1 then -(V + 1) else V + 1);
                  Coefficients (First + Natural_Order (KK)) := Wrap (Wide (V) * Wide (Powers (Shift)));
                  exit when KK = 63;
                  KK := KK + 1;
               end loop;
            end AC_Values;

            Bad : Boolean := False;
         begin
            Ok := Malformed;
            if not H.Progressive or else (SS = 0 and then AH = 0) then
               --  The DC difference, the prediction kept modulo 2**16.
               DC_Value (C (K).DC_Table, Bad);
               if Bad then
                  return;
               end if;
               C (K).Last_DC := (C (K).Last_DC mod 65_536 + V) mod 65_536;
               Coefficients (First) :=
                 Wrap (Wide (C (K).Last_DC) * Wide (if H.Progressive then Powers (AL) else 1));
               if not H.Progressive then
                  AC_Values (1, 63, 0, Bad);
               end if;
            elsif SS = 0 then
               --  DC refine: the next bit of the value.
               Arith_Decode (Data, AR, Fixed, Bit);
               if Bit = 1 then
                  Coefficients (First) :=
                    From_Bits (Bits_Of (Coefficients (First)) or Unsigned_16 (Powers (AL) mod 65_536));
               end if;
            elsif AH = 0 then
               --  A first AC scan starts within the block, and its point
               --  transform is at most 13 (G.1.1.1.1); anything else is
               --  malformed.
               if SS > 63 or else AL > 13 then
                  return;
               end if;
               AC_Values (SS, Natural'Min (SE, 63), AL, Bad);
            else
               --  AC refine (decode_mcu_AC_refine).
               declare
                  Tbl : constant Natural := C (K).AC_Table;
                  P1  : constant Wide := Wide (Powers (AL));
                  Kex : Natural := Natural'Min (SE, 63);
               begin
                  while Kex > 0 and then Coefficients (First + Natural_Order (Kex)) = 0 loop
                     pragma Loop_Invariant (Kex in 1 .. 63);
                     pragma Loop_Variant (Decreases => Kex);
                     Kex := Kex - 1;
                  end loop;
                  KK := Natural'Max (1, SS);
                  while KK <= Natural'Min (SE, 63) loop
                     pragma Loop_Invariant (Arith_Valid (Data, AR) and then KK in 1 .. 63);
                     pragma Loop_Variant (Increases => KK);
                     Idx := 3 * (KK - 1);
                     if KK > Kex then
                        Arith_Decode (Data, AR, ACS (Tbl) (Idx), Bit);
                        exit when Bit = 1;
                     end if;
                     loop
                        pragma Loop_Invariant (Arith_Valid (Data, AR) and then KK in 1 .. Natural'Min (SE, 63)
                                               and then Idx = 3 * (KK - 1) and then KK >= KK'Loop_Entry);
                        pragma Loop_Variant (Increases => KK);
                        declare
                           At_Coef : constant Natural := First + Natural_Order (KK);
                           X       : constant Wide := Wide (Coefficients (At_Coef));
                        begin
                           if X /= 0 then
                              Arith_Decode (Data, AR, ACS (Tbl) (Idx + 2), Bit);
                              if Bit = 1 then
                                 Coefficients (At_Coef) := Wrap (X + (if X < 0 then -P1 else P1));
                              end if;
                              exit;
                           end if;
                           Arith_Decode (Data, AR, ACS (Tbl) (Idx + 1), Bit);
                           if Bit = 1 then
                              Arith_Decode (Data, AR, Fixed, Bit);
                              Coefficients (At_Coef) := Wrap (if Bit = 1 then -P1 else P1);
                              exit;
                           end if;
                        end;
                        if KK = Natural'Min (SE, 63) then
                           Bad := True;
                           exit;
                        end if;
                        KK := KK + 1;
                        Idx := Idx + 3;
                     end loop;
                     exit when Bad or else KK = 63;
                     KK := KK + 1;
                  end loop;
               end;
            end if;
            Ok := (if AR.Ended then Truncated elsif Bad or else AR.Broken then Malformed else Pictura.Ok);
         end Arith_Block;

         --  Decode one block of component K for the scan.
         procedure Block (K : Component_Index; First : Natural; Ok : out Status)
         with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R) and then Arith_Valid (Data, AR),
              Post => Reader_Valid (Data, R) and then Arith_Valid (Data, AR)
         is
            S, V, RS, Run : Integer;
            Bits : Natural;
            KK   : Natural;

            --  The DC difference S bits long, added to the prediction.
            procedure Add_DC
            with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R) and then S in 0 .. 15,
                 Post => Reader_Valid (Data, R)
            is
               DC : Wide;
            begin
               Get_Bits (Data, R, S, Bits);
               DC := Wide (C (K).Last_DC) + Wide (Extend (Bits, S));
               C (K).Last_DC := (if DC in -2**20 .. 2**20 then Integer (DC) else Integer (Wrap (DC)));
            end Add_DC;
         begin
            Ok := Malformed;
            if First < Coefficients'First or else Wide (First) > Wide (Coefficients'Last) - 63
              or else First > Natural'Last - 64
            then
               return;   --  cannot be: the blocks were laid out inside Coefficients
            end if;
            if H.Arithmetic then
               Arith_Block (K, First, Ok);
               return;
            end if;
            if not H.Progressive then
               --  A baseline block: its DC difference, then its AC run-lengths, as
               --  jdhuff.c decode_mcu reads them.
               Decode_Huffman (Data, R, T.DC (C (K).DC_Table), S);
               if S < 0 or else S > 15 then
                  return;
               end if;
               Add_DC;
               Coefficients (First) := Wrap (Wide (C (K).Last_DC));
               KK := 1;
               while KK < 64 loop
                  pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                  Decode_Huffman (Data, R, T.AC (C (K).AC_Table), RS);
                  if RS < 0 then
                     return;
                  end if;
                  Run := RS / 16;
                  S := RS mod 16;
                  if S /= 0 then
                     KK := KK + Run;
                     Get_Bits (Data, R, S, Bits);
                     Coefficients (First + Natural_Order (Natural'Min (KK, 79))) := Wrap (Wide (Extend (Bits, S)));
                  elsif Run /= 15 then
                     exit;
                  else
                     KK := KK + 15;
                  end if;
                  KK := KK + 1;
               end loop;

            elsif SS = 0 then
               if AH = 0 then   --  DC first
                  Decode_Huffman (Data, R, T.DC (C (K).DC_Table), S);
                  if S < 0 or else S > 15 then
                     return;
                  end if;
                  Add_DC;
                  Coefficients (First) := Wrap (Wide (C (K).Last_DC) * Wide (Powers (AL)));
               else             --  DC refine
                  Get_Bits (Data, R, 1, Bits);
                  if Bits = 1 then   --  block[0] |= p1
                     Coefficients (First) :=
                       From_Bits (Bits_Of (Coefficients (First)) or Unsigned_16 (Powers (AL) mod 65_536));
                  end if;
               end if;

            elsif AH = 0 then   --  AC first (jdphuff.c decode_mcu_AC_first)
               if EOB_Run > 0 then
                  EOB_Run := EOB_Run - 1;
               else
                  KK := SS;
                  while KK <= SE loop
                     pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                     Decode_Huffman (Data, R, T.AC (C (K).AC_Table), RS);
                     if RS < 0 then
                        return;
                     end if;
                     Run := RS / 16;
                     S := RS mod 16;
                     if S /= 0 then
                        KK := KK + Run;
                        Get_Bits (Data, R, S, Bits);
                        Coefficients (First + Natural_Order (Natural'Min (KK, 79))) :=
                          Wrap (Wide (Extend (Bits, S)) * Wide (Powers (AL)));
                     elsif Run = 15 then
                        KK := KK + 15;
                     else
                        EOB_Run := Powers (Run);
                        if Run > 0 then
                           Get_Bits (Data, R, Run, Bits);
                           EOB_Run := EOB_Run + Bits;
                        end if;
                        EOB_Run := EOB_Run - 1;
                        exit;
                     end if;
                     KK := KK + 1;
                  end loop;
               end if;

            else   --  AC refine (jdphuff.c decode_mcu_AC_refine)
               declare
                  P1 : constant Wide range 1 .. 65_536 := Wide (Powers (AL));
                  M1 : constant Wide range -65_536 .. -1 := -P1;

                  --  A coefficient already nonzero gets its correction bit.
                  procedure Correct (At_Coef : Natural)
                  with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R)
                               and then At_Coef in Coefficients'Range,
                       Post => Reader_Valid (Data, R)
                  is
                     X : constant Wide := Wide (Coefficients (At_Coef));
                  begin
                     Get_Bits (Data, R, 1, Bits);
                     if Bits = 1 and then (Unsigned_32 (Bits_Of (Coefficients (At_Coef))) and Unsigned_32 (P1)) = 0
                     then
                        Coefficients (At_Coef) := Wrap (X + (if X >= 0 then P1 else M1));
                     end if;
                  end Correct;
               begin
                  KK := SS;
                  if EOB_Run = 0 then
                     while KK <= SE loop
                        pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                        Decode_Huffman (Data, R, T.AC (C (K).AC_Table), RS);
                        if RS < 0 then
                           return;
                        end if;
                        Run := RS / 16;
                        S := RS mod 16;
                        V := 0;
                        if S /= 0 then
                           Get_Bits (Data, R, 1, Bits);
                           V := (if Bits = 1 then Integer (P1) else Integer (M1));
                        elsif Run /= 15 then
                           EOB_Run := Powers (Run);
                           if Run > 0 then
                              Get_Bits (Data, R, Run, Bits);
                              EOB_Run := EOB_Run + Bits;
                           end if;
                           exit;
                        end if;
                        --  Skip Run zero coefficients, correcting the nonzero ones passed.
                        loop
                           pragma Loop_Invariant (Reader_Valid (Data, R) and then Run in 0 .. 15 and then KK <= SE);
                           declare
                              At_Coef : constant Natural := First + Natural_Order (Natural'Min (KK, 79));
                           begin
                              if Coefficients (At_Coef) /= 0 then
                                 Correct (At_Coef);
                              else
                                 Run := Run - 1;
                                 exit when Run < 0;
                              end if;
                           end;
                           KK := KK + 1;
                           exit when KK > SE;
                        end loop;
                        if S /= 0 then
                           Coefficients (First + Natural_Order (Natural'Min (KK, 79))) := Wrap (Wide (V));
                        end if;
                        KK := KK + 1;
                     end loop;
                  end if;
                  if EOB_Run > 0 then
                     while KK <= SE loop
                        pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                        declare
                           At_Coef : constant Natural := First + Natural_Order (Natural'Min (KK, 79));
                        begin
                           if Coefficients (At_Coef) /= 0 then
                              Correct (At_Coef);
                           end if;
                        end;
                        KK := KK + 1;
                     end loop;
                     EOB_Run := EOB_Run - 1;
                  end if;
               end;
            end if;
            Ok := (if R.Ended then Truncated else Pictura.Ok);
         end Block;

         --  A restart marker between MCUs: the bits left go, and the predictions start again.
         procedure Restart (Ok : out Status)
         with Pre  => Data'Last <= Max_Input and then Reader_Valid (Data, R) and then Arith_Valid (Data, AR),
              Post => Reader_Valid (Data, R) and then Arith_Valid (Data, AR)
         is
            P : Natural;
         begin
            R.Count := 0;
            R.Acc := 0;
            if H.Arithmetic then
               --  jdarith.c process_restart: the statistics of the scan's
               --  tables and the predictions start again, and the registers.
               P := (if AR.Marker_At >= 0 then AR.Marker_At else AR.Pos);
               Next_Marker (Data, P, Marker, Found);
               if not Found or else Marker not in 16#D0# .. 16#D7# then
                  Ok := (if Found then Malformed else Truncated);
                  return;
               end if;
               AR := (Pos => P, others => <>);
               for J in 1 .. Natural'Min (NS, Max_Components) loop
                  declare
                     K : constant Component_Index := Order (J);
                  begin
                     if not H.Progressive or else (SS = 0 and then AH = 0) then
                        DCS (C (K).DC_Table) := [others => 0];
                        C (K).Last_DC := 0;
                        C (K).DC_Context := 0;
                     end if;
                     if not H.Progressive or else SS > 0 then
                        ACS (C (K).AC_Table) := [others => 0];
                     end if;
                  end;
               end loop;
               Ok := Pictura.Ok;
               return;
            end if;
            P := (if R.Marker_At >= 0 then R.Marker_At else R.Pos);
            Next_Marker (Data, P, Marker, Found);
            if not Found or else Marker not in 16#D0# .. 16#D7# then
               Ok := (if Found then Malformed else Truncated);
               return;
            end if;
            R.Pos := P;
            R.Marker_At := -1;
            for K in C'Range loop
               C (K).Last_DC := 0;
            end loop;
            EOB_Run := 0;
            Ok := Pictura.Ok;
         end Restart;

         MCUs_Done : Natural := 0;
         Ok        : Status;
      begin
         Result := Malformed;
         if Pos + 1 > Data'Last then
            Result := Truncated;
            return;
         end if;
         Len := Big_Endian_16 (Data, Pos);
         if Pos + 2 > Data'Last then
            Result := Truncated;
            return;
         end if;
         NS := Natural (Data (Pos + 2));
         if NS not in 1 .. H.Components or else Len /= 6 + 2 * NS then
            return;
         elsif Len - 1 > Data'Last - Pos then
            Result := Truncated;
            return;
         end if;
         for J in 1 .. NS loop
            declare
               Id    : constant Byte := Data (Pos + 1 + 2 * J);
               Sel   : constant Natural := Natural (Data (Pos + 2 + 2 * J));
               Which : Natural range 0 .. Max_Components := 0;
            begin
               for K in 1 .. H.Components loop
                  if C (K).Id = Id then
                     Which := K;
                  end if;
               end loop;
               if Which = 0 or else Sel / 16 > 3 or else Sel mod 16 > 3 then
                  return;
               end if;
               Order (J) := Which;
               C (Which).DC_Table := Sel / 16;
               C (Which).AC_Table := Sel mod 16;
            end;
         end loop;
         SS := Natural (Data (Pos + Len - 3));
         SE := Natural (Data (Pos + Len - 2));
         AH := Natural (Data (Pos + Len - 1)) / 16;
         AL := Natural (Data (Pos + Len - 1)) mod 16;
         if H.Progressive then
            if (SS = 0 and then SE /= 0) or else (SS > 0 and then (SE < SS or else SE > 63 or else NS /= 1))
              or else AL > 13 or else AH > 13
            then
               return;
            end if;
         elsif SS /= 0 or else SE /= 63 or else AH /= 0 or else AL /= 0 then
            return;
         end if;

         --  Each component's tables must be there; its quantisation table is latched.
         for J in 1 .. NS loop
            declare
               K : constant Positive := Order (J);
            begin
               if not H.Arithmetic and then (not H.Progressive or else SS = 0) and then AH = 0
                 and then not T.DC (C (K).DC_Table).Defined
               then
                  return;
               elsif not H.Arithmetic and then (not H.Progressive or else SS > 0)
                 and then not T.AC (C (K).AC_Table).Defined
               then
                  return;
               end if;
               if not C (K).Latched then
                  if not T.Quant_Defined (C (K).Quant) then
                     return;
                  end if;
                  C (K).Table := T.Quant (C (K).Quant);
                  C (K).Latched := True;
               end if;
               C (K).Last_DC := 0;
               C (K).DC_Context := 0;
            end;
         end loop;

         R := (Pos => Pos + Len, others => <>);
         AR := (Pos => Pos + Len, others => <>);

         if NS = 1 then
            --  One component: its blocks in its own grid, each an MCU.
            declare
               K  : constant Component_Index := Order (1);
               BW : constant Natural := Natural'Max (1, Ceiling_Div (C (K).Width, 8));
               BH : constant Natural := Natural'Max (1, Ceiling_Div (C (K).Height, 8));
            begin
               for BY in 0 .. BH - 1 loop
                  pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                  for BX in 0 .. BW - 1 loop
                     pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                     if T.Restart > 0 and then MCUs_Done > 0 and then MCUs_Done mod T.Restart = 0 then
                        Restart (Ok);
                        if Ok /= Pictura.Ok then
                           Result := Ok;
                           return;
                        end if;
                     end if;
                     Block (K, Block_At (K, BX, BY), Ok);
                     if Ok /= Pictura.Ok then
                        Result := Ok;
                        return;
                     end if;
                     MCUs_Done := Natural'Min (MCUs_Done, Natural'Last - 1) + 1;
                  end loop;
               end loop;
            end;
         else
            for MY in 0 .. MCUs_Down (H) - 1 loop
               pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
               for MX in 0 .. MCUs_Across (H) - 1 loop
                  pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                  if T.Restart > 0 and then MCUs_Done > 0 and then MCUs_Done mod T.Restart = 0 then
                     Restart (Ok);
                     if Ok /= Pictura.Ok then
                        Result := Ok;
                        return;
                     end if;
                  end if;
                  for J in 1 .. NS loop
                     pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                     declare
                        K : constant Component_Index := Order (J);
                     begin
                        for V in 0 .. C (K).V - 1 loop
                           pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                           for HH in 0 .. C (K).H - 1 loop
                              pragma Loop_Invariant (Reader_Valid (Data, R) and then Arith_Valid (Data, AR));
                              Block (K, Block_At (K, MX * C (K).H + HH, MY * C (K).V + V), Ok);
                              if Ok /= Pictura.Ok then
                                 Result := Ok;
                                 return;
                              end if;
                           end loop;
                        end loop;
                     end;
                  end loop;
                  MCUs_Done := Natural'Min (MCUs_Done, Natural'Last - 1) + 1;
               end loop;
            end loop;
         end if;

         --  On to the marker after the scan.
         Pos := (if H.Arithmetic then (if AR.Marker_At >= 0 then AR.Marker_At else Natural'Min (AR.Pos, Data'Last + 1))
                 elsif R.Marker_At >= 0 then R.Marker_At else Natural'Min (R.Pos, Data'Last + 1));
         Result := Pictura.Ok;
      end Scan;

      --  The samples of every component, then the pixels.
      procedure Finish
      with Pre => Valid (H)
      is
         Samples : Sample_Block;
         Hmax : constant Sampling := Max_H (H);
         Vmax : constant Sampling := Max_V (H);

         Twelve : constant Boolean := H.Precision = 12;
         Width  : constant Wide := (if Twelve then 2 else 1);   --  bytes in a sample, high first

         --  Component K's sample (X, Y); 0 outside Planes, which cannot be.
         function Sample (K : Component_Index; X, Y : Place) return Sample_Value is
           (declare
              A : constant Wide :=
                Wide (C (K).Plane_First) + (Wide (Y) * (8 * Wide (C (K).Blocks_W)) + Wide (X)) * Width;
            begin
              (if A < Wide (Planes'First) or else A + Width - 1 > Wide (Planes'Last) then 0
               elsif Twelve
               then Natural'Min (4_095, Natural (Planes (Natural (A))) * 256 + Natural (Planes (Natural (A) + 1)))
               else Natural (Planes (Natural (A)))));

         procedure Put_Sample (K : Component_Index; X, Y : Place; V : Sample_Value) is
            A : constant Wide :=
              Wide (C (K).Plane_First) + (Wide (Y) * (8 * Wide (C (K).Blocks_W)) + Wide (X)) * Width;
         begin
            if A >= Wide (Planes'First) and then A + Width - 1 <= Wide (Planes'Last) then
               if Twelve then
                  Planes (Natural (A)) := Byte (V / 256);
                  Planes (Natural (A) + 1) := Byte (V mod 256);
               else
                  Planes (Natural (A)) := Byte (Natural'Min (V, 255));
               end if;
            end if;
         end Put_Sample;

         --  Component K's sample for pixel (X, Y), upsampled as libjpeg's
         --  jdsample.c does: fancy (triangular) for 2:1, else replicated.
         function Upsampled (K : Component_Index; X, Y : Natural) return Sample_Value
         with Pre => X < Max_Side and then Y < Max_Side
         is
            HR : constant Positive := Natural'Max (1, Hmax / C (K).H);
            VR : constant Positive := Natural'Max (1, Vmax / C (K).V);
            W  : constant Positive := Natural'Max (1, C (K).Width);
            HD : constant Positive := Natural'Max (1, C (K).Height);
            I  : constant Place := Natural'Min (X / HR, W - 1);
            J  : constant Place := Natural'Min (Y / VR, HD - 1);
         begin
            if HR = 1 and then VR = 1 then
               return Sample (K, I, J);
            elsif HR = 2 and then VR = 1 and then W > 2 then   --  h2v1
               if X mod 2 = 0 then
                  return (if I = 0 then Sample (K, 0, J)
                          else Sample_Value ((3 * Sample (K, I, J) + Sample (K, I - 1, J) + 1) / 4));
               else
                  return (if I = W - 1 then Sample (K, I, J)
                          else Sample_Value ((3 * Sample (K, I, J) + Sample (K, I + 1, J) + 2) / 4));
               end if;
            elsif HR = 1 and then VR = 2 then                  --  h1v2
               declare
                  JN : constant Place :=
                    (if Y mod 2 = 0 then (if J = 0 then 0 else J - 1) else Natural'Min (J + 1, HD - 1));
               begin
                  return Sample_Value ((3 * Sample (K, I, J) + Sample (K, I, JN) + (if Y mod 2 = 0 then 1 else 2)) / 4);
               end;
            elsif HR = 2 and then VR = 2 and then W > 2 then   --  h2v2
               declare
                  JN : constant Place :=
                    (if Y mod 2 = 0 then (if J = 0 then 0 else J - 1) else Natural'Min (J + 1, HD - 1));
                  function Col_Sum (Col : Place) return Natural is
                    (3 * Sample (K, Col, J) + Sample (K, Col, JN));
                  This : constant Natural := Col_Sum (I);
               begin
                  if X mod 2 = 0 then
                     return (if I = 0 then Sample_Value ((This * 4 + 8) / 16)
                             else Sample_Value ((This * 3 + Col_Sum (I - 1) + 8) / 16));
                  else
                     return (if I = W - 1 then Sample_Value ((This * 4 + 7) / 16)
                             else Sample_Value ((This * 3 + Col_Sum (I + 1) + 7) / 16));
                  end if;
               end;
            else
               return Sample (K, I, J);
            end if;
         end Upsampled;
      begin
         for K in 1 .. H.Components loop
            for BY in 0 .. C (K).Blocks_H - 1 loop
               for BX in 0 .. C (K).Blocks_W - 1 loop
                  declare
                     First : constant Natural := Block_At (K, BX, BY);
                  begin
                     --  Always inside: the blocks were laid out in Coefficients.
                     if First >= Coefficients'First and then Wide (First) <= Wide (Coefficients'Last) - 63
                       and then First <= Natural'Last - 64
                     then
                        IDCT (Coefficients, First, C (K).Table, Twelve, Samples);
                        for Y in 0 .. 7 loop
                           for X in 0 .. 7 loop
                              Put_Sample (K, 8 * BX + X, 8 * BY + Y, Samples (8 * Y + X));
                           end loop;
                        end loop;
                     end if;
                  end;
               end loop;
            end loop;
         end loop;

         for Y in 0 .. H.Height - 1 loop
            for X in 0 .. H.Width - 1 loop
               declare
                  At_Pixel : constant Wide := Wide (Image'First) + 4 * (Wide (Y) * Wide (H.Width) + Wide (X));
                  R, G, B  : Sample_Value;
               begin
                  if At_Pixel + 3 <= Wide (Image'Last) then   --  always: Image is large enough
                     if H.Components = 1 then
                        R := Upsampled (1, X, Y);
                        G := R;
                        B := R;
                     elsif H.Components = 4 then
                        declare
                           R8, G8, B8 : Byte;
                        begin
                           CMYK_To_RGB (Byte (Natural'Min (Upsampled (1, X, Y), 255)),
                                        Byte (Natural'Min (Upsampled (2, X, Y), 255)),
                                        Byte (Natural'Min (Upsampled (3, X, Y), 255)),
                                        Byte (Natural'Min (Upsampled (4, X, Y), 255)), YCCK, R8, G8, B8);
                           R := Sample_Value (R8);
                           G := Sample_Value (G8);
                           B := Sample_Value (B8);
                        end;
                     elsif RGB_Colour then
                        R := Upsampled (1, X, Y);
                        G := Upsampled (2, X, Y);
                        B := Upsampled (3, X, Y);
                     else
                        To_RGB (Upsampled (1, X, Y), Upsampled (2, X, Y), Upsampled (3, X, Y), Twelve, R, G, B);
                     end if;
                     --  12 bits given in 8: the high 8.
                     Image (Natural (At_Pixel)) := Byte (if Twelve then R / 16 else Natural'Min (R, 255));
                     Image (Natural (At_Pixel) + 1) := Byte (if Twelve then G / 16 else Natural'Min (G, 255));
                     Image (Natural (At_Pixel) + 2) := Byte (if Twelve then B / 16 else Natural'Min (B, 255));
                     Image (Natural (At_Pixel) + 3) := 255;
                  end if;
               end;
            end loop;
         end loop;
      end Finish;

   begin
      Read_Header (Data, H, Result);
      if Result /= Ok then
         return;
      elsif Coefficients'Length < Coefficient_Count (H) or else Planes'Length < Plane_Size (H)
        or else Image'Length < Image_Size (H)
      then
         Result := Too_Small;
         return;
      end if;

      --  Read again from the start, keeping the tables and the frame.
      Pos := Data'First + 2;
      loop
         pragma Loop_Invariant (Pos >= Data'First and then Pos <= Data'Last + 1);
         Next_Marker (Data, Pos, Marker, Found);
         if not Found then
            Result := Truncated;
            return;
         end if;
         case Marker is
            when 16#C0# | 16#C1# | 16#C2# | 16#C9# | 16#CA# =>
               if Seen_Frame then
                  Result := Malformed;
                  return;
               end if;
               declare
                  Again : Header;
               begin
                  Frame (Data, Marker, Pos, Again, C, Result);
                  if Result /= Ok then
                     return;
                  end if;
               end;
               Seen_Frame := True;
               --  Where each component's blocks and samples go.
               declare
                  Next : Wide := 0;
                  Size : Wide;
                  Per  : constant Wide := (if H.Precision = 12 then 2 else 1);   --  bytes in a sample
               begin
                  for K in 1 .. H.Components loop
                     pragma Loop_Invariant
                       (Next in 0 .. Wide (Coefficients'Length) and then Next * Per <= Wide (Planes'Length));
                     C (K).Width := Ceiling_Div (H.Width * C (K).H, Max_H (H));
                     C (K).Height := Ceiling_Div (H.Height * C (K).V, Max_V (H));
                     C (K).Blocks_W := Blocks_Across (H, K);
                     C (K).Blocks_H := Blocks_Down (H, K);
                     Size := 64 * Wide (C (K).Blocks_W) * Wide (C (K).Blocks_H);
                     --  Never: Coefficient_Count is these sizes' sum.
                     if Next + Size > Wide (Coefficients'Length) or else (Next + Size) * Per > Wide (Planes'Length) then
                        Result := Too_Small;
                        return;
                     end if;
                     C (K).Coef_First := Coefficients'First + Natural (Next);
                     C (K).Plane_First := Planes'First + Natural (Next * Per);
                     Next := Next + Size;
                  end loop;
               end;
               Coefficients (Coefficients'First .. Coefficients'First + Coefficient_Count (H) - 1) :=
                 [others => 0];
            when 16#DA# =>
               if not Seen_Frame then
                  Result := Malformed;
                  return;
               end if;
               Scan (Result);
               if Result /= Ok then
                  return;
               end if;
               Seen_Scan := True;
            when 16#D9# =>
               if not Seen_Scan then
                  Result := Malformed;
                  return;
               end if;
               --  libjpeg's choice of colour space (jdapimin.c): JFIF means YCbCr,
               --  then Adobe's transform, then the component names R, G, B.
               if H.Components = 3 then
                  RGB_Colour :=
                    (if T.JFIF then False
                     elsif T.Adobe then T.Transform = 0
                     else C (1).Id = 82 and then C (2).Id = 71 and then C (3).Id = 66);
               end if;
               --  Four: CMYK unless Adobe's transform says YCCK (any but 0,
               --  which libjpeg takes for YCCK too).
               YCCK := H.Components = 4 and then T.Adobe and then T.Transform /= 0;
               Finish;
               Result := Ok;
               return;
            when 16#D0# .. 16#D7# =>
               null;   --  a stray restart marker, which libjpeg passes over too
            when 16#D8# | 16#01# | 16#C3# | 16#C5# .. 16#C7# | 16#CB# | 16#CD# .. 16#CF# =>
               Result := (if Marker = 16#D8# or else Marker = 16#01# then Malformed else Unsupported);
               return;
            when others =>
               Segment (Data, Marker, Pos, T, Result);
               if Result /= Ok then
                  return;
               end if;
         end case;
      end loop;
   end Decode;

end Pictura.JPEG;
