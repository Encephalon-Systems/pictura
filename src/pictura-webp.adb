with Interfaces;

package body Pictura.WebP with SPARK_Mode is

   --  ------------------------------------------------------------ container

   function Le32 (Data : Byte_Array; I : Natural) return Long_Long_Integer is
     (Long_Long_Integer (Data (I)) + 256 * Long_Long_Integer (Data (I + 1))
      + 65_536 * Long_Long_Integer (Data (I + 2)) + 16_777_216 * Long_Long_Integer (Data (I + 3)))
   with Pre  => I in Data'Range and then I <= Data'Last - 3,
        Post => Le32'Result in 0 .. 2**32 - 1;

   function Is_Tag (Data : Byte_Array; I : Natural; Tag : String) return Boolean is
     (Data (I) = Character'Pos (Tag (Tag'First)) and then Data (I + 1) = Character'Pos (Tag (Tag'First + 1))
      and then Data (I + 2) = Character'Pos (Tag (Tag'First + 2))
      and then Data (I + 3) = Character'Pos (Tag (Tag'First + 3)))
   with Pre => Tag'Length = 4 and then I in Data'Range and then I <= Data'Last - 3;

   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status) is
      Limit    : Natural;   --  the last byte of the RIFF chunk
      Pos      : Natural;
      Extended : Boolean := False;
      Canvas_W, Canvas_H : Natural := 0;
   begin
      H := (others => <>);
      if Data'Length < 20 then
         Result := Truncated;
         return;
      end if;
      if not Is_Tag (Data, Data'First, "RIFF") or else not Is_Tag (Data, Data'First + 8, "WEBP") then
         Result := Malformed;
         return;
      end if;
      declare
         Riff : constant Long_Long_Integer := Le32 (Data, Data'First + 4);
      begin
         Limit := Natural (Long_Long_Integer'Min (Long_Long_Integer (Data'Last),
                                                  Long_Long_Integer (Data'First) + 7 + Riff));
      end;
      Pos := Data'First + 12;
      loop
         pragma Loop_Invariant (Pos >= Data'First + 12 and then Limit <= Data'Last);
         pragma Loop_Variant (Increases => Pos);
         if Pos > Limit or else Limit - Pos < 7 then
            Result := Truncated;   --  no image chunk
            return;
         end if;
         declare
            Size  : constant Long_Long_Integer := Le32 (Data, Pos + 4);
            First : constant Natural := Pos + 8;
         begin
            if Is_Tag (Data, Pos, "VP8L") then
               if Size < 5 or else Long_Long_Integer (First) + Size - 1 > Long_Long_Integer (Limit) then
                  Result := (if Size < 5 then Malformed else Truncated);
                  return;
               end if;
               H.First := First;
               H.Last := Natural (Long_Long_Integer (First) + Size - 1);
               exit;
            elsif Is_Tag (Data, Pos, "VP8 ") or else Is_Tag (Data, Pos, "ANIM") or else Is_Tag (Data, Pos, "ANMF")
            then
               Result := Unsupported;   --  lossy, or an animation
               return;
            elsif Is_Tag (Data, Pos, "VP8X") then
               if Size < 10 or else First + 9 > Limit then
                  Result := (if Size < 10 then Malformed else Truncated);
                  return;
               end if;
               if Data (First) / 2 mod 2 = 1 then
                  Result := Unsupported;   --  the animation flag
                  return;
               end if;
               Extended := True;
               H.Alpha := Data (First) / 16 mod 2 = 1;
               Canvas_W := 1 + Natural (Data (First + 4)) + 256 * Natural (Data (First + 5))
                           + 65_536 * Natural (Data (First + 6));
               Canvas_H := 1 + Natural (Data (First + 7)) + 256 * Natural (Data (First + 8))
                           + 65_536 * Natural (Data (First + 9));
            end if;
            --  The next chunk: its payload is padded to an even length.
            if Long_Long_Integer (First) + Size + Size mod 2 > Long_Long_Integer (Limit) + 1 then
               Result := Truncated;
               return;
            end if;
            Pos := Natural (Long_Long_Integer (First) + Size + Size mod 2);
         end;
      end loop;

      --  The bitstream's header: a signature, then 14 bits of width - 1,
      --  14 of height - 1, the alpha hint and a version of 0.
      declare
         B : constant Natural := H.First;
         B1 : constant Natural := Natural (Data (B + 1));
         B2 : constant Natural := Natural (Data (B + 2));
         B3 : constant Natural := Natural (Data (B + 3));
         B4 : constant Natural := Natural (Data (B + 4));
      begin
         if Data (B) /= 16#2F# or else B4 / 32 /= 0 then
            Result := Malformed;
            return;
         end if;
         H.Width := 1 + B1 + 256 * (B2 mod 64);
         H.Height := 1 + B2 / 64 + 4 * B3 + 1024 * (B4 mod 16);
         if not Extended then
            H.Alpha := B4 / 16 mod 2 = 1;
         elsif Canvas_W /= H.Width or else Canvas_H /= H.Height then
            Result := Malformed;   --  the canvas and the image must agree
            return;
         end if;
      end;
      if H.Width * H.Height > Max_Pixels then
         Result := Too_Large;
         return;
      end if;
      Result := Ok;
   end Read_Header;

   --  -------------------------------------------------------------- VP8L

   Max_Code_Length : constant := 15;
   Max_Alphabet    : constant := 280 + 2048;   --  green, lengths and the largest colour cache

   --  A prefix code in a Code_Array, from Base: Base holds 1 when the code
   --  has one symbol (read with no bits), Base + L the count of codes of
   --  length L, and Base + 16 onwards the symbols in canonical order.
   subtype Length_Value is Natural range 0 .. Max_Code_Length;
   type Length_Array is array (0 .. Max_Alphabet - 1) of Length_Value;
   subtype Code_Count is Natural range 0 .. Max_Alphabet;
   type Count_Array is array (0 .. Max_Code_Length) of Code_Count;

   --  The order the code-length code's lengths are given in.
   type Order_Array is array (0 .. 18) of Natural range 0 .. 18;
   Code_Length_Order : constant Order_Array := [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

   --  Distance codes 1 to 120: an offset of (X, Y) near the pixel, as Y * 16
   --  + 8 - X (RFC 9649, section 4.2.2).
   type Plane_Array is array (1 .. 120) of Natural range 0 .. 127;
   Code_To_Plane : constant Plane_Array :=
     [16#18#, 16#07#, 16#17#, 16#19#, 16#28#, 16#06#, 16#27#, 16#29#, 16#16#, 16#1A#,
      16#26#, 16#2A#, 16#38#, 16#05#, 16#37#, 16#39#, 16#15#, 16#1B#, 16#36#, 16#3A#,
      16#25#, 16#2B#, 16#48#, 16#04#, 16#47#, 16#49#, 16#14#, 16#1C#, 16#35#, 16#3B#,
      16#46#, 16#4A#, 16#24#, 16#2C#, 16#58#, 16#45#, 16#4B#, 16#34#, 16#3C#, 16#03#,
      16#57#, 16#59#, 16#13#, 16#1D#, 16#56#, 16#5A#, 16#23#, 16#2D#, 16#44#, 16#4C#,
      16#55#, 16#5B#, 16#33#, 16#3D#, 16#68#, 16#02#, 16#67#, 16#69#, 16#12#, 16#1E#,
      16#66#, 16#6A#, 16#22#, 16#2E#, 16#54#, 16#5C#, 16#43#, 16#4D#, 16#65#, 16#6B#,
      16#32#, 16#3E#, 16#78#, 16#01#, 16#77#, 16#79#, 16#53#, 16#5D#, 16#11#, 16#1F#,
      16#64#, 16#6C#, 16#42#, 16#4E#, 16#76#, 16#7A#, 16#21#, 16#2F#, 16#75#, 16#7B#,
      16#31#, 16#3F#, 16#63#, 16#6D#, 16#52#, 16#5E#, 16#00#, 16#74#, 16#7C#, 16#41#,
      16#4F#, 16#10#, 16#20#, 16#62#, 16#6E#, 16#30#, 16#73#, 16#7D#, 16#51#, 16#5F#,
      16#40#, 16#72#, 16#7E#, 16#61#, 16#6F#, 16#50#, 16#71#, 16#7F#, 16#60#, 16#70#];

   --  Powers of two, for the block sizes and the bundled indexes.
   type Power_Array is array (0 .. 24) of Positive range 1 .. 2**24;
   Pow : constant Power_Array :=
     [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16_384, 32_768, 65_536,
      2**17, 2**18, 2**19, 2**20, 2**21, 2**22, 2**23, 2**24];

   --  A pixel's channels.
   subtype Channel is Natural range 0 .. 255;
   function Alpha (P : Pixel) return Channel is (Channel (P / 2**24));
   function Red (P : Pixel) return Channel is (Channel (P / 2**16 mod 256));
   function Green (P : Pixel) return Channel is (Channel (P / 2**8 mod 256));
   function Blue (P : Pixel) return Channel is (Channel (P mod 256));

   function Join (A, R, G, B : Integer) return Pixel is
     (Pixel (A mod 256) * 2**24 + Pixel (R mod 256) * 2**16 + Pixel (G mod 256) * 2**8 + Pixel (B mod 256));

   Black : constant Pixel := 16#FF00_0000#;

   function Clamp (V : Integer) return Channel is (if V < 0 then 0 elsif V > 255 then 255 else V);

   --  The predictor's arithmetic, each channel on its own. These have
   --  bodies, not expressions, so that a proof sees only their types.

   --  Each channel of A plus the same channel of B, modulo 256.
   function Add (A, B : Pixel) return Pixel;
   function Add (A, B : Pixel) return Pixel is
   begin
      return Join (Alpha (A) + Alpha (B), Red (A) + Red (B), Green (A) + Green (B), Blue (A) + Blue (B));
   end Add;

   function Average (A, B : Pixel) return Pixel;
   function Average (A, B : Pixel) return Pixel is
   begin
      return Join ((Alpha (A) + Alpha (B)) / 2, (Red (A) + Red (B)) / 2, (Green (A) + Green (B)) / 2,
                   (Blue (A) + Blue (B)) / 2);
   end Average;

   --  Left or top: whichever the gradient L + T - TL is nearer to.
   function Select_Pixel (L, T, TL : Pixel) return Pixel;
   function Select_Pixel (L, T, TL : Pixel) return Pixel is
      To_L : constant Integer :=
        abs (Alpha (T) - Alpha (TL)) + abs (Red (T) - Red (TL)) + abs (Green (T) - Green (TL))
        + abs (Blue (T) - Blue (TL));
      To_T : constant Integer :=
        abs (Alpha (L) - Alpha (TL)) + abs (Red (L) - Red (TL)) + abs (Green (L) - Green (TL))
        + abs (Blue (L) - Blue (TL));
   begin
      return (if To_L < To_T then L else T);
   end Select_Pixel;

   function Add_Subtract_Full (A, B, C : Pixel) return Pixel;
   function Add_Subtract_Full (A, B, C : Pixel) return Pixel is
   begin
      return Join (Clamp (Alpha (A) + Alpha (B) - Alpha (C)), Clamp (Red (A) + Red (B) - Red (C)),
                   Clamp (Green (A) + Green (B) - Green (C)), Clamp (Blue (A) + Blue (B) - Blue (C)));
   end Add_Subtract_Full;

   --  A + (A - B) / 2, the division rounding toward zero (as C's does).
   function Half (A, B : Channel) return Channel is (Clamp (A + (A - B) / 2));

   function Add_Subtract_Half (A, B : Pixel) return Pixel;
   function Add_Subtract_Half (A, B : Pixel) return Pixel is
   begin
      return Join (Half (Alpha (A), Alpha (B)), Half (Red (A), Red (B)), Half (Green (A), Green (B)),
                   Half (Blue (A), Blue (B)));
   end Add_Subtract_Half;

   --  The prediction for a pixel not in the top row or the left column.
   function Predict (Mode : Natural; L, T, TL, TR : Pixel) return Pixel;
   function Predict (Mode : Natural; L, T, TL, TR : Pixel) return Pixel is
   begin
      case Mode is
         when 1      => return L;
         when 2      => return T;
         when 3      => return TR;
         when 4      => return TL;
         when 5      => return Average (Average (L, TR), T);
         when 6      => return Average (L, TL);
         when 7      => return Average (L, T);
         when 8      => return Average (TL, T);
         when 9      => return Average (T, TR);
         when 10     => return Average (Average (L, TL), Average (T, TR));
         when 11     => return Select_Pixel (L, T, TL);
         when 12     => return Add_Subtract_Full (L, T, TL);
         when 13     => return Add_Subtract_Half (Average (L, T), TL);
         when others => return Black;
      end case;
   end Predict;

   function Signed (V : Channel) return Integer is (if V >= 128 then V - 256 else V);

   --  The colour transform's product: two signed bytes, shifted down by 5
   --  (an arithmetic shift, so rounding toward minus infinity).
   function Product (T, C : Channel) return Integer
   with Post => Product'Result in -512 .. 512;
   function Product (T, C : Channel) return Integer is
      P : constant Integer := Signed (T) * Signed (C);
   begin
      return (if P >= 0 then P / 32 else -((-P + 31) / 32));
   end Product;

   --  How many blocks of 2**B cover N.
   function Blocks (N : Positive; B : Natural) return Positive
   with Pre => N <= Max_Side and then B <= 9, Post => Blocks'Result <= Max_Side;
   function Blocks (N : Positive; B : Natural) return Positive is
      R : constant Natural := (N + Pow (B) - 1) / Pow (B);
   begin
      return (if R < 1 then 1 elsif R > Max_Side then Max_Side else R);   --  (the clamps never act)
   end Blocks;

   function LL (N : Integer) return Long_Long_Integer is (Long_Long_Integer (N));

   procedure Decode
     (Data   : Byte_Array;
      H      : Header;
      Image  : in out Byte_Array;
      Pixels : in out Pixel_Array;
      Codes  : in out Code_Array;
      Result : out Status)
   is
      Width  : constant Positive range 1 .. Max_Side := Natural'Min (Natural'Max (H.Width, 1), Max_Side);
      Height : constant Positive range 1 .. Max_Side := Natural'Min (Natural'Max (H.Height, 1), Max_Side);

      --  The bits, low first, from the byte after the bitstream's header.
      subtype Byte_Position is Natural range H.First .. H.Last + 1;
      Byte_At : Byte_Position := Natural'Min (H.First + 5, H.Last + 1);
      Bit_At  : Natural range 0 .. 7 := 0;
      Ended   : Boolean := False;   --  a read past the bitstream's end

      Failed : Boolean := False;
      Why    : Status := Malformed;

      procedure Fail (S : Status) with Post => Failed is
      begin
         if not Failed then
            Failed := True;
            Why := S;
         end if;
      end Fail;

      procedure Read_Bits (N : Natural; V : out Natural)
      with Pre => N <= 24, Post => V < Pow (N)
      is
         Sum    : Natural range 0 .. 2**26 := 0;
         Weight : Positive range 1 .. 2**25 := 1;   --  the next bit's
      begin
         for K in 0 .. N - 1 loop
            if Byte_At >= Byte_Position'Last or else Byte_At < Data'First or else Byte_At > Data'Last
              or else Byte_At = Natural'Last
            then
               Ended := True;
            else
               if Data (Byte_At) / 2**Bit_At mod 2 = 1 and then Sum <= 2**26 - Weight then
                  Sum := Sum + Weight;   --  (the guard never acts: Sum < Weight)
               end if;
               if Bit_At = 7 then
                  Bit_At := 0;
                  Byte_At := Byte_At + 1;
               else
                  Bit_At := Bit_At + 1;
               end if;
            end if;
            if Weight <= 2**24 then   --  (always, in 24 bits at most)
               Weight := 2 * Weight;
            end if;
         end loop;
         V := (if Sum < Pow (N) then Sum else 0);   --  (always the first: Sum has N bits)
      end Read_Bits;

      --  The code with these lengths, written to Store at Base. Fails when
      --  the code is empty, or neither complete nor of one symbol.
      procedure Build (Lengths : Length_Array; N : Positive; Store : in out Code_Array; Base : Natural)
      with Pre => N <= Max_Alphabet and then Base >= Store'First and then Base <= Store'Last
                  and then Store'Last - Base >= 15 + N
      is
         Count  : Count_Array := [others => 0];
         Offset : Count_Array := [others => 0];
         Used   : Code_Count := 0;
         Single : Natural range 0 .. Max_Alphabet - 1 := 0;
         Left   : Integer := 1;
      begin
         for S in 0 .. N - 1 loop
            if Lengths (S) > 0 then
               Count (Lengths (S)) := Count (Lengths (S)) + 1;
               Used := Used + 1;
               Single := S;
            end if;
            pragma Loop_Invariant (Used <= S + 1 and then (for all L in Count'Range => Count (L) <= S + 1));
         end loop;
         if Used = 0 then
            Fail (Malformed);
            return;
         end if;
         Store (Base .. Base + 15) := [others => 0];
         if Used = 1 then   --  one symbol, read with no bits
            Store (Base) := 1;
            Store (Base + 16) := Code_Entry (Single);
            return;
         end if;
         for L in 1 .. Max_Code_Length loop
            Left := 2 * Left - Count (L);
            if Left < 0 then
               Fail (Malformed);   --  more codes than the lengths allow
               return;
            end if;
            Store (Base + L) := Code_Entry (Count (L));
            pragma Loop_Invariant (Left in 0 .. 2**L);
         end loop;
         if Left /= 0 then
            Fail (Malformed);   --  an incomplete code
            return;
         end if;
         for L in 1 .. Max_Code_Length - 1 loop
            if Offset (L) + Count (L) > Max_Alphabet then
               Fail (Malformed);   --  cannot be: the counts add up to Used
               return;
            end if;
            Offset (L + 1) := Offset (L) + Count (L);
         end loop;
         for S in 0 .. N - 1 loop
            if Lengths (S) > 0 then
               if Offset (Lengths (S)) >= N then
                  Fail (Malformed);   --  cannot be, as above
                  return;
               end if;
               Store (Base + 16 + Offset (Lengths (S))) := Code_Entry (S);
               Offset (Lengths (S)) := Offset (Lengths (S)) + 1;
            end if;
         end loop;
      end Build;

      --  The next symbol of the code of N symbols at Base.
      procedure Read_Symbol (Store : Code_Array; Base : Natural; N : Positive; S : out Natural)
      with Pre  => N <= Max_Alphabet and then Base >= Store'First and then Base <= Store'Last
                   and then Store'Last - Base >= 15 + N,
           Post => S < N
      is
         Code  : Natural range 0 .. 2**17 := 0;
         First : Natural range 0 .. 2**16 := 0;
         Index : Natural range 0 .. Max_Alphabet := 0;
         B     : Natural;
      begin
         S := 0;
         if Store (Base) = 1 then
            if Natural (Store (Base + 16)) < N then
               S := Natural (Store (Base + 16));
            else
               Fail (Malformed);
            end if;
            return;
         end if;
         for L in 1 .. Max_Code_Length loop
            pragma Loop_Invariant (S = 0 and then Code <= 2**16 and then First <= 2**16);
            Read_Bits (1, B);
            Code := Code + B;
            declare
               Count : constant Natural := Natural (Store (Base + L));
            begin
               if Code < First then
                  Fail (Malformed);   --  cannot be in a code Build made
                  return;
               end if;
               if Code - First < Count then
                  if Index + (Code - First) >= N then
                     Fail (Malformed);   --  cannot be, as above
                     return;
                  end if;
                  if Natural (Store (Base + 16 + Index + (Code - First))) < N then
                     S := Natural (Store (Base + 16 + Index + (Code - First)));
                  else
                     Fail (Malformed);
                  end if;
                  return;
               end if;
               if Index + Count > Max_Alphabet or else First + Count > 2**15 or else Code > 2**15 then
                  Fail (Malformed);   --  cannot be, as above
                  return;
               end if;
               Index := Index + Count;
               First := 2 * (First + Count);
               Code := 2 * Code;
            end;
         end loop;
         Fail (Malformed);   --  cannot be: the code is complete
      end Read_Symbol;

      --  A prefix code of N symbols, read and written to Store at Base.
      procedure Read_Code (N : Positive; Store : in out Code_Array; Base : Natural)
      with Pre => N <= Max_Alphabet and then Base >= Store'First and then Base <= Store'Last
                  and then Store'Last - Base >= 15 + N
      is
         Lengths : Length_Array := [others => 0];
         Simple  : Natural;
      begin
         Read_Bits (1, Simple);
         if Simple = 1 then
            declare
               Two, Wide, S0, S1 : Natural;
            begin
               Read_Bits (1, Two);
               Read_Bits (1, Wide);
               Read_Bits ((if Wide = 1 then 8 else 1), S0);
               if S0 < N then   --  as libwebp: a symbol past the alphabet is no symbol
                  Lengths (S0) := 1;
               end if;
               if Two = 1 then
                  Read_Bits (8, S1);
                  if S1 < N then
                     Lengths (S1) := 1;
                  end if;
               end if;
            end;
         else
            declare
               Given     : Natural;
               CL        : Length_Array := [others => 0];
               CL_Store  : Code_Array (0 .. 15 + 19) := [others => 0];
               Max_Count : Natural;
               Capped    : Natural;
               Prev      : Length_Value range 1 .. Max_Code_Length := 8;
               Symbol    : Natural range 0 .. Max_Alphabet := 0;
            begin
               Read_Bits (4, Given);
               for K in 0 .. Given + 3 loop
                  declare
                     L : Natural;
                  begin
                     Read_Bits (3, L);
                     CL (Code_Length_Order (K)) := L;
                  end;
               end loop;
               Build (CL, 19, CL_Store, 0);
               if Failed then
                  return;
               end if;
               Read_Bits (1, Capped);
               if Capped = 1 then
                  declare
                     Bits, M : Natural;
                  begin
                     Read_Bits (3, Bits);
                     Read_Bits (2 + 2 * Bits, M);
                     Max_Count := 2 + M;
                     if Max_Count > N then
                        Fail (Malformed);
                        return;
                     end if;
                  end;
               else
                  Max_Count := N;
               end if;
               while Symbol < N and then Max_Count > 0 loop
                  pragma Loop_Variant (Decreases => Max_Count);
                  Max_Count := Max_Count - 1;
                  declare
                     C : Natural;
                  begin
                     Read_Symbol (CL_Store, 0, 19, C);
                     if Failed then
                        return;
                     elsif Ended then
                        Fail (Truncated);
                        return;
                     end if;
                     if C < 16 then
                        Lengths (Symbol) := C;
                        Symbol := Symbol + 1;
                        if C /= 0 then
                           Prev := C;
                        end if;
                     else
                        declare
                           Extra  : constant Natural := (case C is when 16 => 2, when 17 => 3, when others => 7);
                           Offset : constant Natural := (if C = 18 then 11 else 3);
                           Value  : constant Length_Value := (if C = 16 then Prev else 0);
                           R      : Natural;
                        begin
                           Read_Bits (Extra, R);
                           if R + Offset > N - Symbol then
                              Fail (Malformed);
                              return;
                           end if;
                           Lengths (Symbol .. Symbol + R + Offset - 1) := [others => Value];
                           Symbol := Symbol + R + Offset;
                        end;
                     end if;
                  end;
               end loop;
            end;
         end if;
         if Ended then
            Fail (Truncated);
            return;
         end if;
         Build (Lengths, N, Store, Base);
      end Read_Code;

      --  The length or distance of a copy from its prefix symbol.
      procedure Copy_Value (Symbol : Natural; V : out Positive)
      with Pre => Symbol < 40, Post => V <= 2**26
      is
         Extra_Bits : Natural range 0 .. 18;
         E          : Natural;
      begin
         if Symbol < 4 then
            V := Symbol + 1;
            return;
         end if;
         Extra_Bits := (Symbol - 2) / 2;
         Read_Bits (Extra_Bits, E);
         V := (2 + Symbol mod 2) * Pow (Extra_Bits) + E + 1;
      end Copy_Value;

      --  The groups of five prefix codes: each Stride apart in Codes, the
      --  green code's alphabet Green_Size (280 and the colour cache), and
      --  code K of a group Start_Of (K) into it.
      Green_Size : Natural range 280 .. Max_Alphabet := 280;

      function Stride return Positive is (Green_Size + 888);
      function Size_Of (K : Natural) return Positive is
        (case K is when 0 => Green_Size, when 4 => 40, when others => 256)
      with Pre => K <= 4;
      function Start_Of (K : Natural) return Natural is (if K = 0 then 0 else 16 + Green_Size + 272 * (K - 1))
      with Pre => K <= 4;

      --  A group's start in Codes leaves room for the whole group.
      function Group_Ok (B : Integer) return Boolean is
        (B >= 0 and then B >= Codes'First and then B <= Codes'Last and then Codes'Last - B >= Stride - 1);

      --  N groups of five codes for a colour cache of Cache_Size, read into
      --  Codes from its start.
      procedure Read_Groups (N : Positive; Cache_Size : Natural)
      with Pre  => Cache_Size <= 2048,
           Post => (if not Failed then Group_Ok (Codes'First))
      is
      begin
         Green_Size := 280 + Cache_Size;
         if LL (Codes'Last) - LL (Codes'First) < LL (Stride) - 1 then
            Fail (Too_Large);
            return;
         end if;
         for G in 0 .. N - 1 loop
            pragma Loop_Invariant (Group_Ok (Codes'First) and then Green_Size = 280 + Cache_Size);
            declare
               GB : constant Long_Long_Integer := LL (Codes'First) + LL (G) * LL (Stride);
            begin
               if GB < 0 or else GB + LL (Stride) - 1 > LL (Codes'Last) then
                  Fail (Too_Large);   --  more groups than Codes holds
                  return;
               end if;
               for K in 0 .. 4 loop
                  Read_Code (Size_Of (K), Codes, Natural (GB) + Start_Of (K));
                  if Failed then
                     return;
                  end if;
               end loop;
            end;
         end loop;
      end Read_Groups;

      --  The pixels of an image Xs by Ys into Pixels from Base, with the
      --  Groups groups read last. With a map (Map_Bits > 0), each block of
      --  2**Map_Bits pixels on a side is drawn with the group its map pixel
      --  names.
      procedure Read_Pixels
        (Xs, Ys     : Positive;
         Base       : Natural;
         Cache_Bits : Natural;
         Groups     : Positive;
         Map_Base   : Natural;
         Map_Bits   : Natural;
         Map_Width  : Natural)
      with Pre => Xs <= Max_Side and then Ys <= Max_Side and then Base >= Pixels'First
                  and then Base <= Pixels'Last and then Pixels'Last - Base >= Xs * Ys - 1
                  and then Cache_Bits <= 11 and then Map_Bits <= 9 and then Map_Width <= Max_Side
                  and then Group_Ok (Codes'First)
      is
         Total : constant Positive := Xs * Ys;
         Cache : array (0 .. 2047) of Pixel := [others => 0];
         Pos   : Natural := 0;
         Col   : Natural := 0;
         Row   : Natural := 0;
         Group : Natural := Natural'Max (Codes'First, 0);

         --  The group the map names for the pixel at (Col, Row).
         procedure Choose_Group
         with Pre => Group_Ok (Group) and then Row <= Pos and then Pos < Total and then Map_Bits <= 9
                     and then Map_Width <= Max_Side and then Col < Xs,
              Post => Group_Ok (Group)
         is
            Shift : constant Positive := Pow (Map_Bits);
            I     : constant Long_Long_Integer :=
              LL (Map_Base) + LL (Row / Shift) * LL (Map_Width) + LL (Col / Shift);
         begin
            if I < LL (Pixels'First) or else I > LL (Pixels'Last) then
               Fail (Malformed);   --  cannot be: the map covers the image
               return;
            end if;
            declare
               M  : constant Natural := Natural (Pixels (Natural (I)) / 256 mod 65_536);
               GB : constant Long_Long_Integer := LL (Codes'First) + LL (M) * LL (Stride);
            begin
               if M >= Groups or else GB < 0 or else GB > LL (Codes'Last) or else LL (Codes'Last) - GB < LL (Stride) - 1
               then
                  Fail (Malformed);   --  cannot be: Groups is the map's largest + 1
                  return;
               end if;
               Group := Natural (GB);
            end;
         end Choose_Group;

         procedure Put (P : Pixel)
         with Pre  => Pos < Total and then Col < Xs and then Row <= Pos and then Cache_Bits <= 11
                      and then Base >= Pixels'First and then Base <= Pixels'Last
                      and then Pixels'Last - Base >= Total - 1,
              Post => Pos = Pos'Old + 1 and then Col < Xs and then Row <= Pos
         is
         begin
            Pixels (Base + Pos) := P;
            if Cache_Bits > 0 then
               declare
                  use type Interfaces.Unsigned_32;
                  Key : constant Interfaces.Unsigned_32 :=
                    Interfaces.Shift_Right (Interfaces.Unsigned_32 (P) * 16#1E35_A7BD#, 32 - Cache_Bits) mod 2048;
               begin
                  Cache (Natural (Key)) := P;
               end;
            end if;
            Pos := Pos + 1;
            Col := Col + 1;
            if Col = Xs then
               Col := 0;
               Row := Row + 1;
            end if;
         end Put;
      begin
         if Map_Bits > 0 then
            Choose_Group;
         end if;
         while Pos < Total and then not Failed loop
            pragma Loop_Invariant (Group_Ok (Group) and then Col < Xs and then Row <= Pos);
            pragma Loop_Variant (Increases => Pos);
            if Map_Bits > 0 and then Col mod Pow (Map_Bits) = 0 then
               Choose_Group;
            end if;
            declare
               G : Natural;
            begin
               Read_Symbol (Codes, Group + Start_Of (0), Size_Of (0), G);
               if G < 256 then
                  declare
                     R, B, A : Natural;
                  begin
                     Read_Symbol (Codes, Group + Start_Of (1), Size_Of (1), R);
                     Read_Symbol (Codes, Group + Start_Of (2), Size_Of (2), B);
                     Read_Symbol (Codes, Group + Start_Of (3), Size_Of (3), A);
                     Put (Join (A, R, G, B));
                  end;
               elsif G < 280 then
                  declare
                     Length, D_Code : Positive;
                     D_Symbol       : Natural;
                     Distance       : Positive;
                     From           : constant Natural := Pos;
                  begin
                     Copy_Value (G - 256, Length);
                     Read_Symbol (Codes, Group + Start_Of (4), Size_Of (4), D_Symbol);
                     Copy_Value (D_Symbol, D_Code);
                     if D_Code > 120 then
                        Distance := D_Code - 120;
                     else
                        Distance :=
                          Integer'Max (1, (Code_To_Plane (D_Code) / 16) * Xs + 8 - Code_To_Plane (D_Code) mod 16);
                     end if;
                     if Distance > Pos or else Length > Total - Pos then
                        Fail (Malformed);
                        return;
                     end if;
                     for K in 1 .. Length loop
                        pragma Loop_Invariant (Pos = From + K - 1 and then Col < Xs and then Row <= Pos);
                        Put (Pixels (Base + Pos - Distance));
                     end loop;
                     if Map_Bits > 0 and then Col mod Pow (Map_Bits) /= 0 and then Pos < Total then
                        Choose_Group;
                     end if;
                  end;
               else
                  if Cache_Bits = 0 or else G - 280 >= Pow (Cache_Bits) then
                     Fail (Malformed);
                     return;
                  end if;
                  Put (Cache (G - 280));
               end if;
            end;
            if Ended then
               Fail (Truncated);
            end if;
         end loop;
      end Read_Pixels;

      --  The colour cache's size, if the stream has one.
      procedure Read_Cache (Bits : out Natural) with Post => Bits <= 11 is
         Has : Natural;
      begin
         Bits := 0;
         Read_Bits (1, Has);
         if Has = 1 then
            Read_Bits (4, Bits);
            if Bits not in 1 .. 11 then
               Fail (Malformed);
               Bits := 0;
            end if;
         end if;
      end Read_Cache;

      --  Where in Pixels the next transform's data, table or map goes: after
      --  the image, which takes the first Width * Height.
      Free : Natural;

      --  A transform's data, the colour table or the map: an image Xs by Ys
      --  of one group of codes and no map, into Pixels at Free.
      procedure Read_Sub_Image (Xs, Ys : Positive; Base : out Natural)
      with Pre  => Xs <= Max_Side and then Ys <= Max_Side,
           Post => (if not Failed then Base >= Pixels'First and then Base <= Pixels'Last
                    and then Pixels'Last - Base >= Xs * Ys - 1)
      is
         Cache_Bits : Natural;
      begin
         Base := Free;
         if Free < Pixels'First or else Free > Pixels'Last or else Pixels'Last = Natural'Last
           or else Pixels'Last - Free < Xs * Ys - 1
         then
            Fail (Too_Small);   --  cannot be: Pixels_Size holds them all
            return;
         end if;
         Free := Free + Xs * Ys;
         Read_Cache (Cache_Bits);
         if Failed then
            return;
         end if;
         Read_Groups (1, (if Cache_Bits > 0 then Pow (Cache_Bits) else 0));
         if Failed then
            return;
         end if;
         Read_Pixels (Xs, Ys, Base, Cache_Bits, 1, 0, 0, 0);
      end Read_Sub_Image;

      type Transform_Kind is (Predictor, Colour, Subtract_Green, Colour_Indexing);
      type Transform is record
         Kind    : Transform_Kind := Predictor;
         Bits    : Natural range 0 .. 9 := 0;     --  the block size's power of two, or the bundling's
         Xs      : Positive range 1 .. Max_Side := 1;   --  the width when it was read
         Base    : Natural := 0;                  --  its data (or colour table) in Pixels
         Colours : Natural range 0 .. 256 := 0;   --  Colour_Indexing: the table's entries
      end record;
      type Transform_List is array (1 .. 4) of Transform;
      Transforms : Transform_List := [others => <>];
      Count      : Natural range 0 .. 4 := 0;
      Seen       : array (Transform_Kind) of Boolean := [others => False];
      Xs         : Positive range 1 .. Max_Side := Width;   --  the width the image is coded at

      --  The element of a transform's data for the pixel at (X, Y).
      function Element (T : Transform; X, Y : Natural) return Pixel is
        (if LL (T.Base) + LL (Y / Pow (T.Bits)) * LL (Blocks (T.Xs, T.Bits)) + LL (X / Pow (T.Bits))
            in LL (Pixels'First) .. LL (Pixels'Last)
         then Pixels (Natural (LL (T.Base) + LL (Y / Pow (T.Bits)) * LL (Blocks (T.Xs, T.Bits))
                               + LL (X / Pow (T.Bits))))
         else 0);

      procedure Undo_Predictor (T : Transform) is
         Size      : constant Natural := T.Xs * Height;
         B         : constant Natural := Pixels'First;
         X         : Natural := 0;   --  the column
         Y         : Natural := 0;   --  the row
         Row_Start : Natural := 0;   --  the row's first pixel, from B
      begin
         if Pixels'Last - B < Size - 1 then
            Fail (Malformed);   --  cannot be: Pixels holds the image
            return;
         end if;
         for K in 0 .. Size - 1 loop
            pragma Loop_Invariant (X < T.Xs and then Row_Start + X = K
                                   and then (Row_Start = 0 or else Row_Start >= T.Xs) and then Y <= K);
            declare
               At_P : constant Natural := B + K;
               P    : Pixel;
            begin
               if K = 0 then
                  P := Black;
               elsif Row_Start = 0 then
                  P := Pixels (At_P - 1);
               elsif X = 0 then
                  P := Pixels (At_P - T.Xs);
               else
                  P := Predict (Green (Element (T, X, Y)) mod 16, Pixels (At_P - 1), Pixels (At_P - T.Xs),
                                Pixels (At_P - T.Xs - 1), Pixels (At_P - T.Xs + 1));
               end if;
               Pixels (At_P) := Add (Pixels (At_P), P);
            end;
            X := X + 1;
            if X = T.Xs then
               X := 0;
               Y := Y + 1;
               Row_Start := K + 1;
            end if;
         end loop;
      end Undo_Predictor;

      procedure Undo_Colour (T : Transform) is
         Size : constant Natural := T.Xs * Height;
         B    : constant Natural := Pixels'First;
         X    : Natural := 0;
         Y    : Natural := 0;
      begin
         if Pixels'Last - B < Size - 1 then
            Fail (Malformed);   --  cannot be: Pixels holds the image
            return;
         end if;
         for K in 0 .. Size - 1 loop
            pragma Loop_Invariant (X < T.Xs and then Y <= K);
            declare
               E  : constant Pixel := Element (T, X, Y);
               P  : constant Pixel := Pixels (B + K);
               G  : constant Channel := Green (P);
               R  : constant Channel := (Red (P) + Product (Blue (E), G)) mod 256;   --  green to red
               --  green and red to blue
               Bl : constant Channel := ((Blue (P) + Product (Green (E), G)) mod 256 + Product (Red (E), R)) mod 256;
            begin
               Pixels (B + K) := Join (Alpha (P), R, G, Bl);
            end;
            X := X + 1;
            if X = T.Xs then
               X := 0;
               Y := Y + 1;
            end if;
         end loop;
      end Undo_Colour;

      procedure Undo_Subtract_Green (T : Transform) is
         Size : constant Natural := T.Xs * Height;
      begin
         if Pixels'Last - Pixels'First < Size - 1 then
            Fail (Malformed);   --  cannot be: Pixels holds the image
            return;
         end if;
         for K in Pixels'First .. Pixels'First + Size - 1 loop
            declare
               P : constant Pixel := Pixels (K);
            begin
               Pixels (K) := Join (Alpha (P), Red (P) + Green (P), Green (P), Blue (P) + Green (P));
            end;
         end loop;
      end Undo_Subtract_Green;

      --  The indexes, packed 2**Bits to a pixel's green, made colours: the
      --  image widens from Blocks (T.Xs, T.Bits) to T.Xs, from the last
      --  pixel back so that nothing is read after it is written over.
      procedure Undo_Colour_Indexing (T : Transform) with Pre => T.Bits <= 3 is
         Packed_W : constant Positive := Blocks (T.Xs, T.Bits);
         Per      : constant Positive := Pow (T.Bits);
         Bits_Per : constant Positive := 8 / Per;
         B        : constant Long_Long_Integer := LL (Pixels'First);
      begin
         for Y in reverse 0 .. Height - 1 loop
            for X in reverse 0 .. T.Xs - 1 loop
               declare
                  From  : constant Long_Long_Integer := B + LL (Y) * LL (Packed_W) + LL (X / Per);
                  To    : constant Long_Long_Integer := B + LL (Y) * LL (T.Xs) + LL (X);
                  Shift : constant Natural := (if (X mod Per) * Bits_Per <= 7 then (X mod Per) * Bits_Per else 0);
               begin
                  if From >= LL (Pixels'First) and then From <= LL (Pixels'Last)
                    and then To >= LL (Pixels'First) and then To <= LL (Pixels'Last)
                  then
                     declare
                        Index : constant Natural :=
                          Green (Pixels (Natural (From))) / Pow (Shift) mod Pow (Natural'Min (Bits_Per, 8));
                        Entry_At : constant Long_Long_Integer := LL (T.Base) + LL (Index);
                     begin
                        Pixels (Natural (To)) :=
                          (if Index < T.Colours and then Entry_At >= LL (Pixels'First)
                              and then Entry_At <= LL (Pixels'Last)
                           then Pixels (Natural (Entry_At)) else 0);
                     end;
                  end if;
               end;
            end loop;
         end loop;
      end Undo_Colour_Indexing;

      Image_Cache : Natural := 0;
   begin
      Result := Ok;
      if Image'Length < Image_Size (H) or else Pixels'Length < Pixels_Size (H) or else Codes'Length < Group_Size
        or else Pixels'Last - Pixels'First < Width * Height
      then
         Result := Too_Small;
         return;
      end if;
      Free := Pixels'First + Width * Height;

      --  The transforms, each at most once.
      loop
         pragma Loop_Variant (Increases => Count);
         declare
            More : Natural;
         begin
            Read_Bits (1, More);
            exit when More = 0 or else Ended;
         end;
         declare
            K : Natural;
            T : Transform;
         begin
            Read_Bits (2, K);
            T.Kind := Transform_Kind'Val (K);
            if Seen (T.Kind) or else Count = 4 then
               Fail (Malformed);
               exit;
            end if;
            Seen (T.Kind) := True;
            T.Xs := Xs;
            case T.Kind is
               when Predictor | Colour =>
                  declare
                     Bits : Natural;
                  begin
                     Read_Bits (3, Bits);
                     T.Bits := Bits + 2;
                  end;
                  Read_Sub_Image (Blocks (Xs, T.Bits), Blocks (Height, T.Bits), T.Base);
               when Subtract_Green =>
                  null;
               when Colour_Indexing =>
                  declare
                     Colours : Natural;
                  begin
                     Read_Bits (8, Colours);
                     T.Colours := Colours + 1;
                  end;
                  Read_Sub_Image (T.Colours, 1, T.Base);
                  if not Failed then
                     for I in T.Base + 1 .. T.Base + T.Colours - 1 loop   --  each entry is a step from the last
                        Pixels (I) := Add (Pixels (I), Pixels (I - 1));
                     end loop;
                  end if;
                  T.Bits := (if T.Colours <= 2 then 3 elsif T.Colours <= 4 then 2 elsif T.Colours <= 16 then 1 else 0);
                  Xs := Blocks (Xs, T.Bits);
            end case;
            exit when Failed;
            Count := Count + 1;
            Transforms (Count) := T;
         end;
      end loop;

      --  The image: its colour cache, its map of groups, its groups, its pixels.
      if not Failed then
         Read_Cache (Image_Cache);
      end if;
      if not Failed then
         declare
            Has_Map  : Natural;
            Map_Bits : Natural range 0 .. 9 := 0;
            Map_Base : Natural := 0;
            Map_W    : Natural range 0 .. Max_Side := 0;
            Map_H    : Natural range 0 .. Max_Side;
            Groups   : Positive range 1 .. 65_536 := 1;
         begin
            Read_Bits (1, Has_Map);
            if Has_Map = 1 then
               declare
                  Bits : Natural;
               begin
                  Read_Bits (3, Bits);
                  Map_Bits := Bits + 2;
               end;
               Map_W := Blocks (Xs, Map_Bits);
               Map_H := Blocks (Height, Map_Bits);
               pragma Warnings (GNATprove, Off, """Free"" is set by", Reason => "the map is the last sub-image");
               Read_Sub_Image (Map_W, Map_H, Map_Base);
               pragma Warnings (GNATprove, On, """Free"" is set by");
               if not Failed then
                  for I in Map_Base .. Map_Base + Map_W * Map_H - 1 loop
                     Groups := Positive'Max (Groups, Natural (Pixels (I) / 256 mod 65_536) + 1);
                  end loop;
               end if;
            end if;
            if not Failed then
               Read_Groups (Groups, (if Image_Cache > 0 then Pow (Image_Cache) else 0));
            end if;
            if not Failed then
               if Pixels'Last - Pixels'First < Xs * Height - 1 then
                  Fail (Too_Small);   --  cannot be: Xs is at most Width
               else
                  pragma Warnings (GNATprove, Off, "is set by ""Read_Pixels""",
                                   Reason => "the image is the last thing in the bitstream");
                  Read_Pixels (Xs, Height, Pixels'First, Image_Cache, Groups, Map_Base, Map_Bits, Map_W);
                  pragma Warnings (GNATprove, On, "is set by ""Read_Pixels""");
               end if;
            end if;
         end;
      end if;

      --  The transforms undone, the last read first.
      if not Failed then
         for I in reverse 1 .. Count loop
            case Transforms (I).Kind is
               when Predictor       => Undo_Predictor (Transforms (I));
               when Colour          => Undo_Colour (Transforms (I));
               when Subtract_Green  => Undo_Subtract_Green (Transforms (I));
               when Colour_Indexing =>
                  if Transforms (I).Bits <= 3 then
                     Undo_Colour_Indexing (Transforms (I));
                  end if;
            end case;
         end loop;
      end if;
      if Failed then
         Result := Why;
         return;
      end if;

      for K in 0 .. Width * Height - 1 loop
         if Pixels'Last - Pixels'First >= K and then Image'Length / 4 > K then
            declare
               P : constant Pixel := Pixels (Pixels'First + K);
            begin
               Image (Image'First + 4 * K) := Byte (Red (P));
               Image (Image'First + 4 * K + 1) := Byte (Green (P));
               Image (Image'First + 4 * K + 2) := Byte (Blue (P));
               Image (Image'First + 4 * K + 3) := Byte (Alpha (P));
            end;
         end if;
      end loop;
   end Decode;

end Pictura.WebP;
