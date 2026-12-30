with Pictura.WebP.VP8_Tables; use Pictura.WebP.VP8_Tables;

package body Pictura.WebP.Lossy with SPARK_Mode is

   subtype Sample is Natural range 0 .. 255;
   subtype Bit is Natural range 0 .. 1;

   function Clip (V : Integer) return Sample is (if V < 0 then 0 elsif V > 255 then 255 else V);

   function Clamp (V, Low, High : Integer) return Integer is
     (if V < Low then Low elsif V > High then High else V)
   with Pre => Low <= High, Post => Clamp'Result in Low .. High;

   --  V / D rounded down: what C's >> does to a negative int on every
   --  machine libwebp runs on.
   function Floor_Div (V : Integer; D : Positive) return Integer is
     (if V >= 0 then V / D else -((-(V + 1)) / D) - 1)
   with Pre => V > Integer'First;

   function Floor_Div (V : Long_Long_Integer; D : Positive) return Long_Long_Integer is
     (if V >= 0 then V / Long_Long_Integer (D) else -((-(V + 1)) / Long_Long_Integer (D)) - 1)
   with Pre => V > Long_Long_Integer'First;

   --  A value stored in C's int16_t, as libwebp stores its coefficients.
   function Wrap16 (V : Long_Long_Integer) return Integer is
     (Integer ((V + 32_768) mod 65_536) - 32_768)
   with Pre => V in -2**40 .. 2**40, Post => Wrap16'Result in -32_768 .. 32_767;

   --  ----------------------------------------------- the boolean decoder

   --  RFC 6386, section 7, with libwebp's account of the end: past the
   --  last byte it reads zeros, and Eof is set once a bit is decoded that
   --  needed one of them.
   type Bool_Decoder is record
      Pos   : Natural := 0;   --  the next byte to load
      Stop  : Natural := 0;   --  one past the last byte
      Value : Natural range 0 .. 65_535 := 0;
      Span  : Natural range 128 .. 255 := 255;
      Count : Natural range 0 .. 7 := 0;   --  shifts since the last load
      Past  : Boolean := False;   --  a byte past the end is in Value
      Over  : Boolean := False;   --  the next bit needs it
      Eof   : Boolean := False;
   end record;

   function Byte_At (Data : Byte_Array; Pos, Stop : Natural) return Sample is
     (if Pos < Stop and then Pos >= Data'First and then Pos <= Data'Last then Sample (Data (Pos)) else 0);

   procedure Start (D : out Bool_Decoder; Data : Byte_Array; First, Stop : Natural)
   with Pre => First <= Max_Input + 1 and then Stop <= Max_Input + 1
   is
   begin
      D := (Pos => First + 2, Stop => Stop, others => <>);
      D.Value := Byte_At (Data, First, Stop) * 256 + Byte_At (Data, First + 1, Stop);
      D.Past := Stop <= First + 1;
      D.Over := Stop <= First;
      if D.Value >= D.Span * 256 then
         D.Value := D.Span * 256 - 1;   --  only in a damaged stream
      end if;
   end Start;

   procedure Get_Bit (D : in out Bool_Decoder; Data : Byte_Array; Prob : Probability; B : out Bit)
   with Post => D.Stop = D.Stop'Old
   is
      Span  : Natural range 1 .. 255 := D.Span;
      Value : Natural range 0 .. 65_535 := D.Value;
      Split : Natural range 1 .. 255 := Natural'Min (255, 1 + ((D.Span - 1) * Prob) / 256);
   begin
      if D.Over then
         D.Eof := True;
      end if;
      if Split >= Span then
         Split := Span - 1;   --  cannot be: Prob is below 256
      end if;
      if Value >= Split * 256 then
         B := 1;
         Span := Span - Split;
         Value := Natural'Min (Value - Split * 256, 65_535);
      else
         B := 0;
         Span := Split;
      end if;
      if Value >= Span * 256 then
         Value := Span * 256 - 1;   --  only in a damaged stream
      end if;
      for K in 1 .. 7 loop
         exit when Span >= 128;
         pragma Loop_Invariant (Span < 128 and then Value < Span * 256);
         if D.Past then
            D.Over := True;
         end if;
         Span := Span * 2;
         Value := Natural'Min (Value * 2, 65_535);
         if D.Count = 7 then
            D.Count := 0;
            Value := Natural'Min (Value + Byte_At (Data, D.Pos, D.Stop), 65_535);
            if D.Pos >= D.Stop then
               D.Past := True;
            end if;
            if D.Pos < Natural'Last then
               D.Pos := D.Pos + 1;
            end if;
         else
            D.Count := D.Count + 1;
         end if;
         if Value >= Span * 256 then
            Value := Span * 256 - 1;   --  only in a damaged stream
         end if;
      end loop;
      D.Span := (if Span < 128 then 128 else Span);
      D.Value := Natural'Min (Value, D.Span * 256 - 1);
   end Get_Bit;

   --  N bits at even odds, the highest first.
   procedure Get_Value (D : in out Bool_Decoder; Data : Byte_Array; N : Natural; V : out Natural)
   with Pre => N <= 8, Post => V < 2**N and then V <= 255 and then D.Stop = D.Stop'Old
   is
      B : Bit;
   begin
      V := 0;
      for K in 1 .. N loop
         pragma Loop_Invariant (V < 2**(K - 1) and then D.Stop = D.Stop'Loop_Entry);
         Get_Bit (D, Data, 128, B);
         V := V * 2 + B;
      end loop;
   end Get_Value;

   procedure Get_Flag (D : in out Bool_Decoder; Data : Byte_Array; F : out Boolean)
   with Post => D.Stop = D.Stop'Old
   is
      B : Bit;
   begin
      Get_Bit (D, Data, 128, B);
      F := B = 1;
   end Get_Flag;

   --  N bits of magnitude, then a sign.
   procedure Get_Signed (D : in out Bool_Decoder; Data : Byte_Array; N : Natural; V : out Integer)
   with Pre => N <= 8, Post => V in -255 .. 255
   is
      M : Natural;
      S : Boolean;
   begin
      Get_Value (D, Data, N, M);
      Get_Flag (D, Data, S);
      V := (if S then -M else M);
   end Get_Signed;

   --  A field present when its flag is set: N bits and a sign, else 0.
   procedure Get_Optional (D : in out Bool_Decoder; Data : Byte_Array; N : Natural; V : out Integer)
   with Pre => N <= 8, Post => V in -255 .. 255
   is
      Present : Boolean;
   begin
      Get_Flag (D, Data, Present);
      if Present then
         Get_Signed (D, Data, N, V);
      else
         V := 0;
      end if;
   end Get_Optional;

   --  ------------------------------------------------------- constants

   --  Intra modes. A macroblock's: DC, V, H, TM; a 4x4 block's, numbered
   --  as the RFC numbers them.
   subtype Luma_Mode is Natural range 0 .. 3;
   DC_Pred : constant := 0;
   V_Pred  : constant := 1;
   H_Pred  : constant := 2;
   TM_Pred : constant := 3;

   subtype Sub_Mode is Natural range 0 .. 9;
   B_DC : constant := 0;
   B_TM : constant := 1;
   B_VE : constant := 2;
   B_HE : constant := 3;
   B_LD : constant := 4;
   B_RD : constant := 5;
   B_VR : constant := 6;
   B_VL : constant := 7;
   B_HD : constant := 8;
   B_HU : constant := 9;

   --  The 4x4 block modes a macroblock's mode stands for, as context.
   type Implied_Array is array (Luma_Mode) of Sub_Mode;
   Implied : constant Implied_Array := [DC_Pred => B_DC, V_Pred => B_VE, H_Pred => B_HE, TM_Pred => B_TM];

   --  The 4x4 mode tree (section 11.2): a leaf is minus its mode.
   type Tree_Array is array (0 .. 17) of Integer range -9 .. 16;
   Sub_Tree : constant Tree_Array :=
     [-B_DC, 2, -B_TM, 4, -B_VE, 6, 8, 12, -B_HE, 10, -B_RD, -B_VR, -B_LD, 14, -B_VL, 16, -B_HD, -B_HU];

   type Index_Array is array (0 .. 16) of Natural range 0 .. 15;
   Zigzag : constant Index_Array := [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15, 0];
   Band   : constant Index_Array := [0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0];

   --  The extra bits of the token categories 3 to 6, each list ended by 0.
   type Cat_Array is array (0 .. 3, 0 .. 11) of Probability;
   Cat_Probs : constant Cat_Array :=
     [[173, 148, 140, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      [176, 155, 140, 135, 0, 0, 0, 0, 0, 0, 0, 0],
      [180, 157, 141, 134, 130, 0, 0, 0, 0, 0, 0, 0],
      [254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129, 0]];

   function LL (N : Integer) return Long_Long_Integer is (Long_Long_Integer (N));

   --  ---------------------------------------------------------- decode

   procedure Decode
     (Data          : Byte_Array;
      First, Last   : Natural;
      Width, Height : Positive;
      Image         : in out Byte_Array;
      Work          : in out Pixel_Array;
      Result        : out Status)
   is
      Mbs_W : constant Positive range 1 .. 1024 := (Width + 15) / 16;
      Mbs_H : constant Positive range 1 .. 1024 := (Height + 15) / 16;
      Y_W   : constant Positive range 16 .. 16_384 := 16 * Mbs_W;   --  the planes' widths
      C_W   : constant Positive range 8 .. 8192 := 8 * Mbs_W;

      --  The planes in Work, from Work'First: Y, U, V, then the filter
      --  settings of each macroblock.
      U_At    : constant Natural := Y_W * 16 * Mbs_H;
      V_At    : constant Natural := U_At + C_W * 8 * Mbs_H;
      Info_At : constant Natural := V_At + C_W * 8 * Mbs_H;

      type Plane is (Y_Plane, U_Plane, V_Plane);

      function Offset (P : Plane; X, Y : Natural) return Long_Long_Integer is
        (case P is
            when Y_Plane => LL (Y) * LL (Y_W) + LL (X),
            when U_Plane => LL (U_At) + LL (Y) * LL (C_W) + LL (X),
            when V_Plane => LL (V_At) + LL (Y) * LL (C_W) + LL (X))
      with Pre => X <= 16_400 and then Y <= 16_400;

      function In_Work (Off : Long_Long_Integer) return Boolean is
        (Off >= 0 and then Off <= LL (Work'Last) - LL (Work'First));

      function Get (P : Plane; X, Y : Natural) return Sample is
        (if In_Work (Offset (P, X, Y))
         then Sample (Work (Natural (LL (Work'First) + Offset (P, X, Y))) mod 256) else 0)
      with Pre => X <= 16_400 and then Y <= 16_400;

      procedure Put (P : Plane; X, Y : Natural; V : Integer)
      with Pre => X <= 16_400 and then Y <= 16_400
      is
      begin
         if In_Work (Offset (P, X, Y)) then
            Work (Natural (LL (Work'First) + Offset (P, X, Y))) := Pixel (Clip (V));
         end if;
      end Put;

      --  A sample for prediction: above the frame 127, left of it 129.
      function Edge (P : Plane; X, Y : Integer) return Sample is
        (if Y < 0 then 127 elsif X < 0 then 129 else Get (P, X, Y))
      with Pre => X in -1 .. 16_400 and then Y in -1 .. 16_400;

      Failed : Boolean := False;
      Why    : Status := Malformed;

      procedure Fail (S : Status) with Post => Failed is
      begin
         if not Failed then
            Failed := True;
            Why := S;
         end if;
      end Fail;

      --  The frame header's fields.
      Part0_Size : constant Natural :=
        (if Last - First >= 2
         then (Natural (Data (First)) + 256 * Natural (Data (First + 1))
               + 65_536 * Natural (Data (First + 2))) / 32
         else 0);

      P0 : Bool_Decoder;
      type Part_Array is array (0 .. 7) of Bool_Decoder;
      Parts : Part_Array;
      Num_Parts : Positive range 1 .. 8 := 1;

      type Four_Ints is array (0 .. 3) of Integer range -255 .. 255;
      Update_Map     : Boolean := False;
      type Seg_Prob_Array is array (0 .. 2) of Probability;
      Seg_Probs : Seg_Prob_Array := [others => 255];

      Filter_Type  : Natural range 0 .. 2 := 0;   --  none, simple, normal

      type Quant is record
         Y1_DC, Y1_AC, Y2_DC, Y2_AC, UV_DC, UV_AC : Natural range 0 .. 1024 := 4;
      end record;
      type Quant_Array is array (0 .. 3) of Quant;
      Quants : Quant_Array;

      type Filter_Setting is record
         Limit     : Natural range 0 .. 200 := 0;   --  0: none
         Interior  : Natural range 0 .. 63 := 0;
         Hev       : Natural range 0 .. 2 := 0;
      end record;
      type Setting_Array is array (0 .. 3, Boolean) of Filter_Setting;
      Settings : Setting_Array;

      Token_Probs_Now : Token_Prob_Array := Token_Probs;
      Use_Skip : Boolean := False;
      Skip_P   : Probability := 0;

      --  The contexts: the modes of the 4x4 blocks above and to the left,
      --  and which blocks above and to the left had coefficients.
      type Mode_Row is array (0 .. 4095) of Sub_Mode;
      Top_Modes : Mode_Row := [others => B_DC];
      type Flag_Row is array (0 .. 4095) of Bit;
      Top_Y  : Flag_Row := [others => 0];
      Top_U  : Flag_Row := [others => 0];
      Top_V  : Flag_Row := [others => 0];
      Top_DC : Flag_Row := [others => 0];
      type Four_Modes is array (0 .. 3) of Sub_Mode;
      type Four_Flags is array (0 .. 3) of Bit;
      Left_Modes : Four_Modes;
      Left_Y : Four_Flags;
      Left_U, Left_V : Four_Flags;
      Left_DC : Bit;

      --  One macroblock's coefficients: 16 Y blocks, 4 U, 4 V, 16 each.
      type Coeff_Array is array (0 .. 383) of Integer range -32_768 .. 32_767;
      Coeffs : Coeff_Array := [others => 0];

      --  ------------------------------------------------- the header

      procedure Read_Header
      with Pre => First <= Last and then Last <= Max_Input and then First >= Data'First
                  and then Last <= Data'Last
      is
         F : Boolean;   --  a flag read past: its value changes nothing here
         V : Natural;
         S : Integer;
         Use_Segment    : Boolean;
         Absolute_Delta : Boolean := True;
         Quantizer      : Four_Ints := [others => 0];
         Strength       : Four_Ints := [others => 0];
         Simple         : Boolean;
         Level          : Natural range 0 .. 63;
         Sharpness      : Natural range 0 .. 7;
         Use_LF_Delta   : Boolean;
         Ref_Delta      : Four_Ints := [others => 0];
         Mode_Delta     : Four_Ints := [others => 0];
         pragma Warnings (GNATprove, Off, """F"" is set by", Reason => "flags libwebp reads and then ignores");
      begin
         if Part0_Size > Last - First - 9 or else Last > Max_Input then
            Fail (Malformed);   --  cannot be: Decode checked
            return;
         end if;
         Start (P0, Data, First + 10, First + 10 + Part0_Size);
         Get_Flag (P0, Data, F);   --  the colour space: one is defined
         Get_Flag (P0, Data, F);   --  the clamping type: libwebp always clamps

         --  Segments (section 9.3).
         Get_Flag (P0, Data, Use_Segment);
         if Use_Segment then
            Get_Flag (P0, Data, Update_Map);
            Get_Flag (P0, Data, F);
            if F then
               Get_Flag (P0, Data, Absolute_Delta);
               for I in Four_Ints'Range loop
                  Get_Optional (P0, Data, 7, Quantizer (I));
               end loop;
               for I in Four_Ints'Range loop
                  Get_Optional (P0, Data, 6, Strength (I));
               end loop;
            end if;
            if Update_Map then
               for I in Seg_Prob_Array'Range loop
                  Get_Flag (P0, Data, F);
                  if F then
                     Get_Value (P0, Data, 8, V);
                     Seg_Probs (I) := V;
                  end if;
               end loop;
            end if;
         end if;
         if P0.Eof then
            Fail (Malformed);
            return;
         end if;

         --  The loop filter (section 9.6).
         Get_Flag (P0, Data, Simple);
         Get_Value (P0, Data, 6, V);
         Level := V;
         Get_Value (P0, Data, 3, V);
         Sharpness := V;
         Get_Flag (P0, Data, Use_LF_Delta);
         if Use_LF_Delta then
            Get_Flag (P0, Data, F);
            if F then
               for I in Four_Ints'Range loop
                  Get_Flag (P0, Data, F);
                  if F then
                     Get_Signed (P0, Data, 6, S);
                     Ref_Delta (I) := S;
                  end if;
               end loop;
               for I in Four_Ints'Range loop
                  Get_Flag (P0, Data, F);
                  if F then
                     Get_Signed (P0, Data, 6, S);
                     Mode_Delta (I) := S;
                  end if;
               end loop;
            end if;
         end if;
         Filter_Type := (if Level = 0 then 0 elsif Simple then 1 else 2);
         if P0.Eof then
            Fail (Malformed);
            return;
         end if;

         --  The token partitions (section 9.5): the sizes of all but the
         --  last, then the partitions.
         Get_Value (P0, Data, 2, V);
         Num_Parts := 2**V;
         declare
            Rest  : constant Natural := First + 10 + Part0_Size;   --  past the first partition
            Sizes : constant Natural := 3 * (Num_Parts - 1);
            At_P  : Natural;
            Left  : Natural;
         begin
            if Rest > Last + 1 or else Last + 1 - Rest < Sizes then
               Fail (Truncated);
               return;
            end if;
            At_P := Rest + Sizes;
            Left := Last + 1 - At_P;
            for P in 0 .. Num_Parts - 2 loop
               pragma Loop_Invariant (At_P + Left = Last + 1 and then At_P >= Rest + Sizes);
               declare
                  B : constant Natural := Rest + 3 * P;
                  Size : Natural := 0;
               begin
                  if B + 2 <= Last then   --  cannot fail: the sizes fit before At_P
                     Size := Natural (Data (B)) + 256 * Natural (Data (B + 1)) + 65_536 * Natural (Data (B + 2));
                  end if;
                  Size := Natural'Min (Size, Left);
                  Start (Parts (P), Data, At_P, At_P + Size);
                  At_P := At_P + Size;
                  Left := Left - Size;
               end;
            end loop;
            Start (Parts (Num_Parts - 1), Data, At_P, At_P + Left);
            if Left = 0 then
               Fail (Truncated);   --  the last partition is empty
               return;
            end if;
         end;

         --  The quantizers (section 9.6, as libwebp computes the steps).
         declare
            Base : Natural;
            Y1_DC, Y2_DC, Y2_AC, UV_DC, UV_AC : Integer;
         begin
            Get_Value (P0, Data, 7, Base);
            Get_Optional (P0, Data, 4, Y1_DC);
            Get_Optional (P0, Data, 4, Y2_DC);
            Get_Optional (P0, Data, 4, Y2_AC);
            Get_Optional (P0, Data, 4, UV_DC);
            Get_Optional (P0, Data, 4, UV_AC);
            for I in Quant_Array'Range loop
               declare
                  Q : constant Integer :=
                    (if not Use_Segment then Base
                     elsif Absolute_Delta then Quantizer (I) else Quantizer (I) + Base);
                  M : Quant renames Quants (I);
               begin
                  M.Y1_DC := DC_Steps (Clamp (Q + Y1_DC, 0, 127));
                  M.Y1_AC := AC_Steps (Clamp (Q, 0, 127));
                  M.Y2_DC := 2 * DC_Steps (Clamp (Q + Y2_DC, 0, 127));
                  M.Y2_AC := Natural'Max (8, AC_Steps (Clamp (Q + Y2_AC, 0, 127)) * 101_581 / 65_536);
                  M.UV_DC := DC_Steps (Clamp (Q + UV_DC, 0, 117));
                  M.UV_AC := AC_Steps (Clamp (Q + UV_AC, 0, 127));
               end;
            end loop;
         end;

         Get_Flag (P0, Data, F);   --  whether the probabilities persist: one frame here

         --  The token probabilities' updates (section 13.4), and the
         --  probability that a macroblock is skipped.
         for I in Token_Prob_Array'Range loop
            declare
               B : Bit;
            begin
               Get_Bit (P0, Data, Update_Probs (I), B);
               if B = 1 then
                  Get_Value (P0, Data, 8, V);
                  Token_Probs_Now (I) := V;
               end if;
            end;
         end loop;
         Get_Flag (P0, Data, Use_Skip);
         if Use_Skip then
            Get_Value (P0, Data, 8, V);
            Skip_P := V;
         end if;

         --  Each segment's filter, for a macroblock of 4x4 blocks and not
         --  (libwebp's PrecomputeFilterStrengths).
         for Seg in 0 .. 3 loop
            for I4 in Boolean loop
               declare
                  Base_Level : constant Integer :=
                    (if not Use_Segment then Level
                     elsif Absolute_Delta then Strength (Seg) else Strength (Seg) + Level);
                  L : Integer := Base_Level;
                  Inside : Integer;
               begin
                  if Use_LF_Delta then
                     L := L + Ref_Delta (0);
                     if I4 then
                        L := L + Mode_Delta (0);
                     end if;
                  end if;
                  L := Clamp (L, 0, 63);
                  if L > 0 then
                     Inside := L;
                     if Sharpness > 0 then
                        Inside := (if Sharpness > 4 then Inside / 4 else Inside / 2);
                        Inside := Integer'Min (Inside, 9 - Sharpness);
                     end if;
                     Inside := Integer'Max (Inside, 1);
                     Settings (Seg, I4) :=
                       (Limit    => 2 * L + Inside,
                        Interior => Inside,
                        Hev      => (if L >= 40 then 2 elsif L >= 15 then 1 else 0));
                  else
                     Settings (Seg, I4) := (others => 0);
                  end if;
               end;
            end loop;
         end loop;
         pragma Warnings (GNATprove, On, """F"" is set by");
      end Read_Header;

      --  ----------------------------------------------- the residuals

      --  The block's tokens from N on (section 13): its coefficients,
      --  dequantized, into Coeffs (Base ..); the result is where the last
      --  ended, as libwebp counts it.
      procedure Read_Coeffs
        (T      : in out Bool_Decoder;
         Kind   : Natural;
         Ctx    : Natural;
         DC, AC : Natural;
         From   : Natural;
         Base   : Natural;
         Out_At : out Natural)
      with Pre  => Kind <= 3 and then Ctx <= 2 and then From <= 1 and then DC <= 1024 and then AC <= 1024
                   and then Base <= 368,
           Post => Out_At in From .. 16
      is
         N : Natural range 0 .. 16 := From;
         C : Natural range 0 .. 2 := Ctx;
         B : Bit;

         function Prob (Node : Natural) return Probability is
           (Token_Probs_Now (((Kind * 8 + Band (N)) * 3 + C) * 11 + Node))
         with Pre => Node <= 10 and then Kind <= 3;

         --  A token's magnitude past 1 (libwebp's GetLargeValue).
         procedure Large (V : out Positive) with Pre => Kind <= 3, Post => V <= 2048 + 67 is
            B, B1, B0 : Bit;
         begin
            Get_Bit (T, Data, Prob (3), B);
            if B = 0 then
               Get_Bit (T, Data, Prob (4), B);
               if B = 0 then
                  V := 2;
               else
                  Get_Bit (T, Data, Prob (5), B);
                  V := 3 + B;
               end if;
            else
               Get_Bit (T, Data, Prob (6), B);
               if B = 0 then
                  Get_Bit (T, Data, Prob (7), B);
                  if B = 0 then
                     Get_Bit (T, Data, 159, B);
                     V := 5 + B;
                  else
                     Get_Bit (T, Data, 165, B1);
                     Get_Bit (T, Data, 145, B0);
                     V := 7 + 2 * B1 + B0;
                  end if;
               else
                  Get_Bit (T, Data, Prob (8), B1);
                  Get_Bit (T, Data, Prob (9 + B1), B0);
                  declare
                     Cat   : constant Natural range 0 .. 3 := 2 * B1 + B0;
                     Extra : Natural := 0;
                  begin
                     for I in 0 .. 10 loop
                        exit when Cat_Probs (Cat, I) = 0;
                        pragma Loop_Invariant (Extra < 2**I);
                        Get_Bit (T, Data, Cat_Probs (Cat, I), B);
                        Extra := 2 * Extra + B;
                     end loop;
                     V := Natural'Min (3 + 8 * 2**Cat + Extra, 2048 + 67);
                  end;
               end if;
            end if;
         end Large;

      begin
         Out_At := 16;
         for Step in 1 .. 17 loop
            exit when N = 16;
            pragma Loop_Invariant (N >= From and then N < 16);
            Get_Bit (T, Data, Prob (0), B);
            if B = 0 then
               Out_At := N;   --  the end of the block
               return;
            end if;
            for Zeros in 1 .. 16 loop
               pragma Loop_Invariant (N in From .. 15);
               Get_Bit (T, Data, Prob (1), B);
               exit when B = 1;
               N := N + 1;
               C := 0;
               if N = 16 then
                  return;
               end if;
            end loop;
            declare
               V    : Positive;
               Sign : Bit;
            begin
               Get_Bit (T, Data, Prob (2), B);
               if B = 0 then
                  V := 1;
                  C := 1;
               else
                  Large (V);
                  C := 2;
               end if;
               Get_Bit (T, Data, 128, Sign);
               Coeffs (Base + Zigzag (N)) :=
                 Wrap16 ((if Sign = 1 then -LL (V) else LL (V)) * LL (if N > 0 then AC else DC));
            end;
            N := N + 1;
         end loop;
      end Read_Coeffs;

      --  -------------------------------------------- the transforms

      --  The inverse DCT of Coeffs (Base .. Base + 15), added to the 4x4
      --  block at (X0, Y0) (libwebp's TransformOne).
      procedure Add_Block (P : Plane; Base : Natural; X0, Y0 : Natural)
      with Pre => Base <= 368 and then X0 <= 16_380 and then Y0 <= 16_380
      is
         type Temp is array (0 .. 15) of Long_Long_Integer range -2**24 .. 2**24;
         Tmp : Temp := [others => 0];

         function Mul1 (A : Long_Long_Integer) return Long_Long_Integer is (Floor_Div (A * 20_091, 65_536) + A)
         with Pre => A in -2**24 .. 2**24, Post => Mul1'Result in -2**25 .. 2**25;
         function Mul2 (A : Long_Long_Integer) return Long_Long_Integer is (Floor_Div (A * 35_468, 65_536))
         with Pre => A in -2**24 .. 2**24, Post => Mul2'Result in -2**25 .. 2**25;

         function Cap (A : Long_Long_Integer) return Long_Long_Integer is
           (if A < -2**24 then -2**24 elsif A > 2**24 then 2**24 else A);
      begin
         for I in 0 .. 3 loop   --  down each column
            declare
               C0 : constant Long_Long_Integer := LL (Coeffs (Base + I));
               C1 : constant Long_Long_Integer := LL (Coeffs (Base + 4 + I));
               C2 : constant Long_Long_Integer := LL (Coeffs (Base + 8 + I));
               C3 : constant Long_Long_Integer := LL (Coeffs (Base + 12 + I));
               A : constant Long_Long_Integer := C0 + C2;
               B : constant Long_Long_Integer := C0 - C2;
               C : constant Long_Long_Integer := Mul2 (C1) - Mul1 (C3);
               D : constant Long_Long_Integer := Mul1 (C1) + Mul2 (C3);
            begin
               Tmp (4 * I) := Cap (A + D);
               Tmp (4 * I + 1) := Cap (B + C);
               Tmp (4 * I + 2) := Cap (B - C);
               Tmp (4 * I + 3) := Cap (A - D);
            end;
         end loop;
         for I in 0 .. 3 loop   --  along each row
            declare
               DC : constant Long_Long_Integer := Tmp (I) + 4;
               A : constant Long_Long_Integer := DC + Tmp (8 + I);
               B : constant Long_Long_Integer := DC - Tmp (8 + I);
               C : constant Long_Long_Integer := Mul2 (Tmp (4 + I)) - Mul1 (Tmp (12 + I));
               D : constant Long_Long_Integer := Mul1 (Tmp (4 + I)) + Mul2 (Tmp (12 + I));

               procedure Store (X : Natural; V : Long_Long_Integer)
               with Pre => X <= 3 and then V in -2**28 .. 2**28 and then X0 <= 16_380 and then Y0 <= 16_380
                           and then I <= 3
               is
               begin
                  Put (P, X0 + X, Y0 + I, Get (P, X0 + X, Y0 + I) + Integer (Floor_Div (V, 8)));
               end Store;
            begin
               Store (0, A + D);
               Store (1, B + C);
               Store (2, B - C);
               Store (3, A - D);
            end;
         end loop;
      end Add_Block;

      --  The inverse Walsh-Hadamard transform of the second-order block,
      --  its results the 16 Y blocks' DCs (libwebp's TransformWHT).
      type DC_Array is array (0 .. 15) of Integer range -32_768 .. 32_767;

      procedure Undo_WHT (In_DC : DC_Array) with Post => True is
         type Temp is array (0 .. 15) of Integer range -2**18 .. 2**18;
         Tmp : Temp := [others => 0];
      begin
         for I in 0 .. 3 loop
            declare
               A0 : constant Integer := In_DC (I) + In_DC (12 + I);
               A1 : constant Integer := In_DC (4 + I) + In_DC (8 + I);
               A2 : constant Integer := In_DC (4 + I) - In_DC (8 + I);
               A3 : constant Integer := In_DC (I) - In_DC (12 + I);
            begin
               Tmp (I) := A0 + A1;
               Tmp (8 + I) := A0 - A1;
               Tmp (4 + I) := A3 + A2;
               Tmp (12 + I) := A3 - A2;
            end;
         end loop;
         for I in 0 .. 3 loop
            declare
               DC : constant Integer := Tmp (4 * I) + 3;
               A0 : constant Integer := DC + Tmp (4 * I + 3);
               A1 : constant Integer := Tmp (4 * I + 1) + Tmp (4 * I + 2);
               A2 : constant Integer := Tmp (4 * I + 1) - Tmp (4 * I + 2);
               A3 : constant Integer := DC - Tmp (4 * I + 3);
            begin
               Coeffs (16 * (4 * I)) := Wrap16 (LL (Floor_Div (A0 + A1, 8)));
               Coeffs (16 * (4 * I + 1)) := Wrap16 (LL (Floor_Div (A3 + A2, 8)));
               Coeffs (16 * (4 * I + 2)) := Wrap16 (LL (Floor_Div (A0 - A1, 8)));
               Coeffs (16 * (4 * I + 3)) := Wrap16 (LL (Floor_Div (A3 - A2, 8)));
            end;
         end loop;
      end Undo_WHT;

      --  ----------------------------------------------- prediction

      function Avg2 (S, T : Sample) return Sample is ((S + T + 1) / 2);
      function Avg3 (S, T, U : Sample) return Sample is ((S + 2 * T + U + 2) / 4);

      --  A whole block of Size predicted at (X0, Y0): a macroblock's luma
      --  (16) or chroma (8). DC uses the edges the frame has.
      procedure Predict_Block (P : Plane; Mode : Luma_Mode; X0, Y0 : Natural; Size : Positive;
                               At_Left, At_Top : Boolean)
      with Pre => Size <= 16 and then X0 <= 16_368 and then Y0 <= 16_368
      is
         Corner : constant Sample := Edge (P, X0 - 1, Y0 - 1);
         Shift_Bits : constant Natural range 3 .. 4 := (if Size = 16 then 4 else 3);
         Sum : Natural := 0;
         DC  : Sample;
      begin
         case Mode is
            when DC_Pred =>
               if At_Left and then At_Top then
                  DC := 128;
               elsif At_Top then
                  for J in 0 .. Size - 1 loop
                     pragma Loop_Invariant (Sum <= 255 * J);
                     Sum := Sum + Edge (P, X0 - 1, Y0 + J);
                  end loop;
                  DC := Clip ((Sum + Size / 2) / 2**Shift_Bits);
               elsif At_Left then
                  for I in 0 .. Size - 1 loop
                     pragma Loop_Invariant (Sum <= 255 * I);
                     Sum := Sum + Edge (P, X0 + I, Y0 - 1);
                  end loop;
                  DC := Clip ((Sum + Size / 2) / 2**Shift_Bits);
               else
                  for I in 0 .. Size - 1 loop
                     pragma Loop_Invariant (Sum <= 510 * I);
                     Sum := Sum + Edge (P, X0 + I, Y0 - 1) + Edge (P, X0 - 1, Y0 + I);
                  end loop;
                  DC := Clip ((Sum + Size) / 2**(Shift_Bits + 1));
               end if;
               for J in 0 .. Size - 1 loop
                  for I in 0 .. Size - 1 loop
                     Put (P, X0 + I, Y0 + J, DC);
                  end loop;
               end loop;
            when V_Pred =>
               for J in 0 .. Size - 1 loop
                  for I in 0 .. Size - 1 loop
                     Put (P, X0 + I, Y0 + J, Edge (P, X0 + I, Y0 - 1));
                  end loop;
               end loop;
            when H_Pred =>
               for J in 0 .. Size - 1 loop
                  for I in 0 .. Size - 1 loop
                     Put (P, X0 + I, Y0 + J, Edge (P, X0 - 1, Y0 + J));
                  end loop;
               end loop;
            when TM_Pred =>
               for J in 0 .. Size - 1 loop
                  for I in 0 .. Size - 1 loop
                     Put (P, X0 + I, Y0 + J, Edge (P, X0 - 1, Y0 + J) + Edge (P, X0 + I, Y0 - 1) - Corner);
                  end loop;
               end loop;
         end case;
      end Predict_Block;

      --  A 4x4 luma block predicted at (X0, Y0), block (BX, BY) of the
      --  macroblock (MX, MY) (section 12.3, as libwebp reads the edges).
      procedure Predict_Sub (Mode : Sub_Mode; MX, MY, BX, BY : Natural)
      with Pre => MX < Mbs_W and then MY < Mbs_H and then BX <= 3 and then BY <= 3
      is
         X0 : constant Natural := 16 * MX + 4 * BX;
         Y0 : constant Natural := 16 * MY + 4 * BY;
         type Edge_Array is array (-1 .. 7) of Sample;
         Top : Edge_Array := [others => 0];   --  the row above, from the corner to four past the block
         type Left_Array is array (0 .. 3) of Sample;
         Left : Left_Array;
         I, J, K, L, X, A, B, C, D, E, F, G, H : Sample;

         procedure Set (Col, Row : Natural; V : Sample)
         with Pre => Col <= 3 and then Row <= 3 and then X0 <= 16_380 and then Y0 <= 16_380
         is
         begin
            Put (Y_Plane, X0 + Col, Y0 + Row, V);
         end Set;
      begin
         for N in -1 .. 3 loop
            Top (N) := Edge (Y_Plane, X0 + N, Y0 - 1);
         end loop;
         for N in 4 .. 7 loop
            if BX < 3 then
               Top (N) := Edge (Y_Plane, X0 + N, Y0 - 1);
            elsif MY = 0 then
               Top (N) := 127;
            elsif MX = Mbs_W - 1 then
               Top (N) := Get (Y_Plane, 16 * MX + 15, 16 * MY - 1);   --  the frame's last column, repeated
            else
               Top (N) := Get (Y_Plane, 16 * MX + 12 + N, 16 * MY - 1);   --  above the next macroblock
            end if;
         end loop;
         Left := [for N in Left_Array'Range => Edge (Y_Plane, X0 - 1, Y0 + N)];
         X := Top (-1);
         A := Top (0); B := Top (1); C := Top (2); D := Top (3);
         E := Top (4); F := Top (5); G := Top (6); H := Top (7);
         I := Left (0); J := Left (1); K := Left (2); L := Left (3);
         case Mode is
            when B_DC =>
               declare
                  DC : constant Sample := (A + B + C + D + I + J + K + L + 4) / 8;
               begin
                  for R in 0 .. 3 loop
                     for Q in 0 .. 3 loop
                        Set (Q, R, DC);
                     end loop;
                  end loop;
               end;
            when B_TM =>
               for R in 0 .. 3 loop
                  for Q in 0 .. 3 loop
                     Set (Q, R, Clip (Left (R) + Top (Q) - X));
                  end loop;
               end loop;
            when B_VE =>
               for R in 0 .. 3 loop
                  Set (0, R, Avg3 (X, A, B));
                  Set (1, R, Avg3 (A, B, C));
                  Set (2, R, Avg3 (B, C, D));
                  Set (3, R, Avg3 (C, D, E));
               end loop;
            when B_HE =>
               for Q in 0 .. 3 loop
                  Set (Q, 0, Avg3 (X, I, J));
                  Set (Q, 1, Avg3 (I, J, K));
                  Set (Q, 2, Avg3 (J, K, L));
                  Set (Q, 3, Avg3 (K, L, L));
               end loop;
            when B_LD =>
               Set (0, 0, Avg3 (A, B, C));
               Set (1, 0, Avg3 (B, C, D)); Set (0, 1, Avg3 (B, C, D));
               Set (2, 0, Avg3 (C, D, E)); Set (1, 1, Avg3 (C, D, E)); Set (0, 2, Avg3 (C, D, E));
               Set (3, 0, Avg3 (D, E, F)); Set (2, 1, Avg3 (D, E, F));
               Set (1, 2, Avg3 (D, E, F)); Set (0, 3, Avg3 (D, E, F));
               Set (3, 1, Avg3 (E, F, G)); Set (2, 2, Avg3 (E, F, G)); Set (1, 3, Avg3 (E, F, G));
               Set (3, 2, Avg3 (F, G, H)); Set (2, 3, Avg3 (F, G, H));
               Set (3, 3, Avg3 (G, H, H));
            when B_RD =>
               Set (0, 3, Avg3 (J, K, L));
               Set (1, 3, Avg3 (I, J, K)); Set (0, 2, Avg3 (I, J, K));
               Set (2, 3, Avg3 (X, I, J)); Set (1, 2, Avg3 (X, I, J)); Set (0, 1, Avg3 (X, I, J));
               Set (3, 3, Avg3 (A, X, I)); Set (2, 2, Avg3 (A, X, I));
               Set (1, 1, Avg3 (A, X, I)); Set (0, 0, Avg3 (A, X, I));
               Set (3, 2, Avg3 (B, A, X)); Set (2, 1, Avg3 (B, A, X)); Set (1, 0, Avg3 (B, A, X));
               Set (3, 1, Avg3 (C, B, A)); Set (2, 0, Avg3 (C, B, A));
               Set (3, 0, Avg3 (D, C, B));
            when B_VR =>
               Set (0, 0, Avg2 (X, A)); Set (1, 2, Avg2 (X, A));
               Set (1, 0, Avg2 (A, B)); Set (2, 2, Avg2 (A, B));
               Set (2, 0, Avg2 (B, C)); Set (3, 2, Avg2 (B, C));
               Set (3, 0, Avg2 (C, D));
               Set (0, 3, Avg3 (K, J, I));
               Set (0, 2, Avg3 (J, I, X));
               Set (0, 1, Avg3 (I, X, A)); Set (1, 3, Avg3 (I, X, A));
               Set (1, 1, Avg3 (X, A, B)); Set (2, 3, Avg3 (X, A, B));
               Set (2, 1, Avg3 (A, B, C)); Set (3, 3, Avg3 (A, B, C));
               Set (3, 1, Avg3 (B, C, D));
            when B_VL =>
               Set (0, 0, Avg2 (A, B));
               Set (1, 0, Avg2 (B, C)); Set (0, 2, Avg2 (B, C));
               Set (2, 0, Avg2 (C, D)); Set (1, 2, Avg2 (C, D));
               Set (3, 0, Avg2 (D, E)); Set (2, 2, Avg2 (D, E));
               Set (0, 1, Avg3 (A, B, C));
               Set (1, 1, Avg3 (B, C, D)); Set (0, 3, Avg3 (B, C, D));
               Set (2, 1, Avg3 (C, D, E)); Set (1, 3, Avg3 (C, D, E));
               Set (3, 1, Avg3 (D, E, F)); Set (2, 3, Avg3 (D, E, F));
               Set (3, 2, Avg3 (E, F, G));
               Set (3, 3, Avg3 (F, G, H));
            when B_HD =>
               Set (0, 0, Avg2 (I, X)); Set (2, 1, Avg2 (I, X));
               Set (0, 1, Avg2 (J, I)); Set (2, 2, Avg2 (J, I));
               Set (0, 2, Avg2 (K, J)); Set (2, 3, Avg2 (K, J));
               Set (0, 3, Avg2 (L, K));
               Set (3, 0, Avg3 (A, B, C));
               Set (2, 0, Avg3 (X, A, B));
               Set (1, 0, Avg3 (I, X, A)); Set (3, 1, Avg3 (I, X, A));
               Set (1, 1, Avg3 (J, I, X)); Set (3, 2, Avg3 (J, I, X));
               Set (1, 2, Avg3 (K, J, I)); Set (3, 3, Avg3 (K, J, I));
               Set (1, 3, Avg3 (L, K, J));
            when B_HU =>
               Set (0, 0, Avg2 (I, J));
               Set (2, 0, Avg2 (J, K)); Set (0, 1, Avg2 (J, K));
               Set (2, 1, Avg2 (K, L)); Set (0, 2, Avg2 (K, L));
               Set (1, 0, Avg3 (I, J, K));
               Set (3, 0, Avg3 (J, K, L)); Set (1, 1, Avg3 (J, K, L));
               Set (3, 1, Avg3 (K, L, L)); Set (1, 2, Avg3 (K, L, L));
               Set (3, 2, L); Set (2, 2, L); Set (0, 3, L);
               Set (1, 3, L); Set (2, 3, L); Set (3, 3, L);
         end case;
      end Predict_Sub;

      --  ------------------------------------------- one macroblock

      procedure Read_Macroblock (MX, MY : Natural; T : in out Bool_Decoder)
      with Pre => MX < Mbs_W and then MY < Mbs_H
      is
         Segment : Natural range 0 .. 3 := 0;
         Skip    : Bit := 0;
         B       : Bit;
         Is_I4   : Boolean;
         Y_Mode  : Luma_Mode := DC_Pred;
         UV_Mode : Luma_Mode;
         type Sub_Array is array (0 .. 15) of Sub_Mode;
         Subs : Sub_Array := [others => B_DC];
         All_Zero : Boolean := True;
      begin
         --  The modes, from the first partition (section 11).
         if Update_Map then
            Get_Bit (P0, Data, Seg_Probs (0), B);
            if B = 0 then
               Get_Bit (P0, Data, Seg_Probs (1), B);
               Segment := B;
            else
               Get_Bit (P0, Data, Seg_Probs (2), B);
               Segment := 2 + B;
            end if;
         end if;
         if Use_Skip then
            Get_Bit (P0, Data, Skip_P, Skip);
         end if;
         Get_Bit (P0, Data, 145, B);
         Is_I4 := B = 0;
         if not Is_I4 then
            Get_Bit (P0, Data, 156, B);
            if B = 1 then
               Get_Bit (P0, Data, 128, B);
               Y_Mode := (if B = 1 then TM_Pred else H_Pred);
            else
               Get_Bit (P0, Data, 163, B);
               Y_Mode := (if B = 1 then V_Pred else DC_Pred);
            end if;
            for N in 0 .. 3 loop
               Top_Modes (4 * MX + N) := Implied (Y_Mode);
               Left_Modes (N) := Implied (Y_Mode);
            end loop;
         else
            for BY in 0 .. 3 loop
               declare
                  L : Sub_Mode := Left_Modes (BY);
               begin
                  for BX in 0 .. 3 loop
                     declare
                        Above : constant Sub_Mode := Top_Modes (4 * MX + BX);
                        Node  : Integer range -9 .. 16 := 0;
                     begin
                        for Steps in 1 .. 9 loop
                           pragma Loop_Invariant (Node in 0 .. 16);
                           Get_Bit (P0, Data, Mode_Probs ((Above * 10 + L) * 9 + Node / 2), B);
                           Node := Sub_Tree (Node + B);
                           exit when Node <= 0;
                        end loop;
                        L := (if Node <= 0 then -Node else B_DC);
                        Subs (4 * BY + BX) := L;
                        Top_Modes (4 * MX + BX) := L;
                     end;
                  end loop;
                  Left_Modes (BY) := L;
               end;
            end loop;
         end if;
         Get_Bit (P0, Data, 142, B);
         if B = 0 then
            UV_Mode := DC_Pred;
         else
            Get_Bit (P0, Data, 114, B);
            if B = 0 then
               UV_Mode := V_Pred;
            else
               Get_Bit (P0, Data, 183, B);
               UV_Mode := (if B = 1 then TM_Pred else H_Pred);
            end if;
         end if;

         --  The residuals, from the row's token partition (libwebp's
         --  ParseResiduals).
         Coeffs := [others => 0];
         if Skip = 1 then
            for N in 0 .. 3 loop
               Top_Y (4 * MX + N) := 0;
               Left_Y (N) := 0;
            end loop;
            for N in 0 .. 1 loop
               Top_U (2 * MX + N) := 0;
               Top_V (2 * MX + N) := 0;
               Left_U (N) := 0;
               Left_V (N) := 0;
            end loop;
            if not Is_I4 then
               Top_DC (MX) := 0;
               Left_DC := 0;
            end if;
         else
            declare
               Q     : constant Quant := Quants (Segment);
               From  : Natural range 0 .. 1 := 0;
               Kind  : Natural range 0 .. 3 := 3;
               Ended : Natural;
            begin
               if not Is_I4 then
                  declare
                     DCs : DC_Array;
                     Save : constant Coeff_Array := Coeffs;
                  begin
                     Read_Coeffs (T, 1, Top_DC (MX) + Left_DC, Q.Y2_DC, Q.Y2_AC, 0, 0, Ended);
                     DCs := [for N in DC_Array'Range => Coeffs (N)];
                     Coeffs := Save;
                     Top_DC (MX) := (if Ended > 0 then 1 else 0);
                     Left_DC := Top_DC (MX);
                     if Ended > 1 then
                        Undo_WHT (DCs);
                     else
                        for N in 0 .. 15 loop
                           Coeffs (16 * N) := Wrap16 (LL (Floor_Div (DCs (0) + 3, 8)));
                        end loop;
                     end if;
                  end;
                  From := 1;
                  Kind := 0;
               end if;
               for BY in 0 .. 3 loop
                  declare
                     L : Bit := Left_Y (BY);
                  begin
                     for BX in 0 .. 3 loop
                        Read_Coeffs (T, Kind, L + Top_Y (4 * MX + BX), Q.Y1_DC, Q.Y1_AC, From,
                                     16 * (4 * BY + BX), Ended);
                        L := (if Ended > From then 1 else 0);
                        Top_Y (4 * MX + BX) := L;
                        if Ended > 1 or else Coeffs (16 * (4 * BY + BX)) /= 0 then
                           All_Zero := False;
                        end if;
                     end loop;
                     Left_Y (BY) := L;
                  end;
               end loop;
               for Ch in 0 .. 1 loop
                  for BY in 0 .. 1 loop
                     declare
                        L : Bit := (if Ch = 0 then Left_U (BY) else Left_V (BY));
                     begin
                        for BX in 0 .. 1 loop
                           Read_Coeffs (T, 2, L + (if Ch = 0 then Top_U (2 * MX + BX) else Top_V (2 * MX + BX)),
                                        Q.UV_DC, Q.UV_AC, 0, 256 + 64 * Ch + 16 * (2 * BY + BX), Ended);
                           L := (if Ended > 0 then 1 else 0);
                           if Ch = 0 then
                              Top_U (2 * MX + BX) := L;
                           else
                              Top_V (2 * MX + BX) := L;
                           end if;
                           if Ended > 1 or else Coeffs (256 + 64 * Ch + 16 * (2 * BY + BX)) /= 0 then
                              All_Zero := False;
                           end if;
                        end loop;
                        if Ch = 0 then
                           Left_U (BY) := L;
                        else
                           Left_V (BY) := L;
                        end if;
                     end;
                  end loop;
               end loop;
            end;
         end if;

         --  Reconstruction: prediction, then the residual added.
         if Is_I4 then
            for N in 0 .. 15 loop
               Predict_Sub (Subs (N), MX, MY, N mod 4, N / 4);
               Add_Block (Y_Plane, 16 * N, 16 * MX + 4 * (N mod 4), 16 * MY + 4 * (N / 4));
            end loop;
         else
            Predict_Block (Y_Plane, Y_Mode, 16 * MX, 16 * MY, 16, MX = 0, MY = 0);
            for N in 0 .. 15 loop
               Add_Block (Y_Plane, 16 * N, 16 * MX + 4 * (N mod 4), 16 * MY + 4 * (N / 4));
            end loop;
         end if;
         Predict_Block (U_Plane, UV_Mode, 8 * MX, 8 * MY, 8, MX = 0, MY = 0);
         Predict_Block (V_Plane, UV_Mode, 8 * MX, 8 * MY, 8, MX = 0, MY = 0);
         for N in 0 .. 3 loop
            Add_Block (U_Plane, 256 + 16 * N, 8 * MX + 4 * (N mod 2), 8 * MY + 4 * (N / 2));
            Add_Block (V_Plane, 320 + 16 * N, 8 * MX + 4 * (N mod 2), 8 * MY + 4 * (N / 2));
         end loop;

         --  Its filter: the segment's, and whether inner edges are filtered.
         declare
            Inner : constant Boolean := Is_I4 or else not (Skip = 1 or else All_Zero);
            Off   : constant Long_Long_Integer := LL (Info_At) + LL (MY) * LL (Mbs_W) + LL (MX);
         begin
            if In_Work (Off) then
               Work (Natural (LL (Work'First) + Off)) :=
                 Pixel (Segment + (if Is_I4 then 4 else 0) + (if Inner then 8 else 0));
            end if;
         end;
      end Read_Macroblock;

      --  ------------------------------------------- the loop filter

      type Line is array (-4 .. 3) of Integer range -1 .. 255;

      --  The filters across one edge, at one place along it: L (-4 .. -1)
      --  the samples before the edge, L (0 .. 3) after (section 15, as
      --  libwebp's dec.c computes them).
      function Abs_Diff (A, B : Integer) return Natural is (abs (A - B))
      with Pre => A in -1 .. 255 and then B in -1 .. 255;

      function S1 (V : Integer) return Integer is (Clamp (V, -128, 127));
      function S2 (V : Integer) return Integer is (Clamp (V, -16, 15));

      function Filter2 (In_L : Line) return Line with Post => True is   --  two pixels changed
         L : Line := In_L;
         A  : constant Integer := 3 * (L (0) - L (-1)) + S1 (L (-2) - L (1));
         A1 : constant Integer := S2 (Floor_Div (A + 4, 8));
         A2 : constant Integer := S2 (Floor_Div (A + 3, 8));
      begin
         L (-1) := Clip (L (-1) + A2);
         L (0) := Clip (L (0) - A1);
         return L;
      end Filter2;

      function Filter4 (In_L : Line) return Line with Post => True is   --  four
         L : Line := In_L;
         A  : constant Integer := 3 * (L (0) - L (-1));
         A1 : constant Integer := S2 (Floor_Div (A + 4, 8));
         A2 : constant Integer := S2 (Floor_Div (A + 3, 8));
         A3 : constant Integer := Floor_Div (A1 + 1, 2);
      begin
         L (-2) := Clip (L (-2) + A3);
         L (-1) := Clip (L (-1) + A2);
         L (0) := Clip (L (0) - A1);
         L (1) := Clip (L (1) - A3);
         return L;
      end Filter4;

      function Filter6 (In_L : Line) return Line with Post => True is   --  six
         L : Line := In_L;
         A  : constant Integer := S1 (3 * (L (0) - L (-1)) + S1 (L (-2) - L (1)));
         A1 : constant Integer := Floor_Div (27 * A + 63, 128);
         A2 : constant Integer := Floor_Div (18 * A + 63, 128);
         A3 : constant Integer := Floor_Div (9 * A + 63, 128);
      begin
         L (-3) := Clip (L (-3) + A3);
         L (-2) := Clip (L (-2) + A2);
         L (-1) := Clip (L (-1) + A1);
         L (0) := Clip (L (0) - A1);
         L (1) := Clip (L (1) - A2);
         L (2) := Clip (L (2) - A3);
         return L;
      end Filter6;

      type Edge_Kind is (Simple_Edge, Macroblock_Edge, Inner_Edge);

      --  Count places along the edge whose first sample after it is at
      --  (X, Y); Across is 1 for an edge between columns, the plane's
      --  width for one between rows.
      procedure Filter_Edge (P : Plane; X, Y : Natural; Vertical : Boolean; Count : Positive;
                             Kind : Edge_Kind; Thresh, Interior, Hev : Natural)
      with Pre => X <= 16_384 and then Y <= 16_384 and then (if Vertical then X >= 4 else Y >= 4)
                  and then Count <= 16
                  and then Thresh <= 300 and then Interior <= 63 and then Hev <= 2
      is
         T2 : constant Natural := 2 * Thresh + 1;
      begin
         for N in 0 .. Count - 1 loop
            declare
               L : Line;
               Px : constant Natural := (if Vertical then X else X + N);
               Py : constant Natural := (if Vertical then Y + N else Y);
               type Coords is array (-4 .. 3) of Natural range 0 .. 16_400;
               Sx, Sy : Coords := [others => 0];   --  each sample's place
            begin
               if Px <= 16_396 and then Py <= 16_396 and then (if Vertical then Px >= 4 else Py >= 4) then
                  for K in Line'Range loop
                     Sx (K) := (if Vertical then Px + K else Px);
                     Sy (K) := (if Vertical then Py else Py + K);
                     L (K) := Get (P, Sx (K), Sy (K));
                  end loop;
                  if 4 * Abs_Diff (L (-1), L (0)) + Abs_Diff (L (-2), L (1)) <= T2 then
                     if Kind = Simple_Edge then
                        L := Filter2 (L);
                     elsif Abs_Diff (L (-4), L (-3)) <= Interior and then Abs_Diff (L (-3), L (-2)) <= Interior
                       and then Abs_Diff (L (-2), L (-1)) <= Interior and then Abs_Diff (L (3), L (2)) <= Interior
                       and then Abs_Diff (L (2), L (1)) <= Interior and then Abs_Diff (L (1), L (0)) <= Interior
                     then
                        if Abs_Diff (L (-2), L (-1)) > Hev or else Abs_Diff (L (1), L (0)) > Hev then
                           L := Filter2 (L);
                        elsif Kind = Macroblock_Edge then
                           L := Filter6 (L);
                        else
                           L := Filter4 (L);
                        end if;
                     end if;
                     for K in -3 .. 2 loop
                        Put (P, Sx (K), Sy (K), L (K));
                     end loop;
                  end if;
               end if;
            end;
         end loop;
      end Filter_Edge;

      --  One macroblock's edges, in libwebp's order: the left edge, the
      --  inner columns, the top edge, the inner rows.
      procedure Filter_Macroblock (MX, MY : Natural)
      with Pre => MX < Mbs_W and then MY < Mbs_H
      is
         Off : constant Long_Long_Integer := LL (Info_At) + LL (MY) * LL (Mbs_W) + LL (MX);
         Code : constant Natural :=
           (if In_Work (Off) then Natural (Work (Natural (LL (Work'First) + Off)) mod 16) else 0);
         S : constant Filter_Setting := Settings (Code mod 4, Code / 4 mod 2 = 1);
         Inner : constant Boolean := Code / 8 = 1;
         X0 : constant Natural := 16 * MX;
         Y0 : constant Natural := 16 * MY;
         C_X0 : constant Natural := 8 * MX;
         C_Y0 : constant Natural := 8 * MY;
      begin
         if S.Limit = 0 then
            return;
         end if;
         if Filter_Type = 1 then
            if MX > 0 then
               Filter_Edge (Y_Plane, X0, Y0, True, 16, Simple_Edge, S.Limit + 4, 0, 0);
            end if;
            if Inner then
               for K in 1 .. 3 loop
                  Filter_Edge (Y_Plane, X0 + 4 * K, Y0, True, 16, Simple_Edge, S.Limit, 0, 0);
               end loop;
            end if;
            if MY > 0 then
               Filter_Edge (Y_Plane, X0, Y0, False, 16, Simple_Edge, S.Limit + 4, 0, 0);
            end if;
            if Inner then
               for K in 1 .. 3 loop
                  Filter_Edge (Y_Plane, X0, Y0 + 4 * K, False, 16, Simple_Edge, S.Limit, 0, 0);
               end loop;
            end if;
         else
            if MX > 0 then
               Filter_Edge (Y_Plane, X0, Y0, True, 16, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
               Filter_Edge (U_Plane, C_X0, C_Y0, True, 8, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
               Filter_Edge (V_Plane, C_X0, C_Y0, True, 8, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
            end if;
            if Inner then
               for K in 1 .. 3 loop
                  Filter_Edge (Y_Plane, X0 + 4 * K, Y0, True, 16, Inner_Edge, S.Limit, S.Interior, S.Hev);
               end loop;
               Filter_Edge (U_Plane, C_X0 + 4, C_Y0, True, 8, Inner_Edge, S.Limit, S.Interior, S.Hev);
               Filter_Edge (V_Plane, C_X0 + 4, C_Y0, True, 8, Inner_Edge, S.Limit, S.Interior, S.Hev);
            end if;
            if MY > 0 then
               Filter_Edge (Y_Plane, X0, Y0, False, 16, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
               Filter_Edge (U_Plane, C_X0, C_Y0, False, 8, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
               Filter_Edge (V_Plane, C_X0, C_Y0, False, 8, Macroblock_Edge, S.Limit + 4, S.Interior, S.Hev);
            end if;
            if Inner then
               for K in 1 .. 3 loop
                  Filter_Edge (Y_Plane, X0, Y0 + 4 * K, False, 16, Inner_Edge, S.Limit, S.Interior, S.Hev);
               end loop;
               Filter_Edge (U_Plane, C_X0, C_Y0 + 4, False, 8, Inner_Edge, S.Limit, S.Interior, S.Hev);
               Filter_Edge (V_Plane, C_X0, C_Y0 + 4, False, 8, Inner_Edge, S.Limit, S.Interior, S.Hev);
            end if;
         end if;
      end Filter_Macroblock;

      --  ------------------------------------------------- RGB out

      --  libwebp's fixed-point conversion (yuv.h): 14 bits, then 6 off.
      function Mult_Hi (V : Sample; C : Natural) return Natural is (V * C / 256)
      with Pre => C <= 40_000;

      function Clip8 (V : Integer) return Sample is
        (if V in 0 .. 16_383 then V / 64 elsif V < 0 then 0 else 255);

      --  A row's U or V at column X: from Near, the chroma row nearer it,
      --  and Far, the other (libwebp's UpsampleRgbaLinePair).
      function Chroma (P : Plane; Near, Far : Natural; X : Natural) return Sample
      with Pre => P /= Y_Plane and then Near <= 8192 and then Far <= 8192 and then X < Width
      is
         Count : constant Positive := (Width + 1) / 2;   --  chroma columns in the image

         function N (K : Natural) return Sample is (Get (P, K, Near)) with Pre => K <= 8192 and then Near <= 8192;
         function F (K : Natural) return Sample is (Get (P, K, Far)) with Pre => K <= 8192 and then Far <= 8192;
      begin
         if X = 0 then
            return (3 * N (0) + F (0) + 2) / 4;
         elsif X mod 2 = 1 and then (X + 1) / 2 >= Count then
            return (3 * N (X / 2) + F (X / 2) + 2) / 4;   --  the last column of an even width
         else
            declare
               K   : constant Positive := (X + 1) / 2;
               Avg : constant Natural := N (K - 1) + N (K) + F (K - 1) + F (K) + 8;
            begin
               if X mod 2 = 1 then
                  return Clip (((Avg + 2 * (N (K) + F (K - 1))) / 8 + N (K - 1)) / 2);
               else
                  return Clip (((Avg + 2 * (N (K - 1) + F (K))) / 8 + N (K)) / 2);
               end if;
            end;
         end if;
      end Chroma;

      procedure Write_RGB with Post => True is
      begin
         for R in 0 .. Height - 1 loop
            declare
               C_Rows : constant Positive := (Height + 1) / 2;
               Near : constant Natural range 0 .. 8191 :=
                 (if R = 0 then 0 elsif R mod 2 = 1 then (R - 1) / 2 else R / 2);
               Far  : constant Natural range 0 .. 8191 :=
                 (if R = 0 then 0
                  elsif R mod 2 = 1 then (if (R + 1) / 2 < C_Rows then (R + 1) / 2 else (R - 1) / 2)
                  else R / 2 - 1);
            begin
               for X in 0 .. Width - 1 loop
                  declare
                     Y  : constant Natural := Mult_Hi (Get (Y_Plane, X, R), 19_077);
                     U  : constant Sample := Chroma (U_Plane, Near, Far, X);
                     V  : constant Sample := Chroma (V_Plane, Near, Far, X);
                     At_K : constant Long_Long_Integer := LL (Image'First) + 4 * (LL (R) * LL (Width) + LL (X));
                  begin
                     if At_K + 2 <= LL (Image'Last) then
                        Image (Natural (At_K)) := Byte (Clip8 (Y + Mult_Hi (V, 26_149) - 14_234));
                        Image (Natural (At_K) + 1) :=
                          Byte (Clip8 (Y - Mult_Hi (U, 6_419) - Mult_Hi (V, 13_320) + 8_708));
                        Image (Natural (At_K) + 2) := Byte (Clip8 (Y + Mult_Hi (U, 33_050) - 17_685));
                     end if;
                  end;
               end loop;
            end;
         end loop;
      end Write_RGB;

   begin
      Result := Ok;
      if LL (Work'Length) < LL (Work_Size (Width, Height)) or else LL (Image'Length) < 4 * LL (Width) * LL (Height)
      then
         Result := Too_Small;
         return;
      end if;
      if Last - First < 10 or else Part0_Size > Last - First - 9 then
         Result := Malformed;   --  cannot be: Read_Header checked both
         return;
      end if;

      Read_Header;
      if Failed then
         Result := Why;
         return;
      end if;

      for MY in 0 .. Mbs_H - 1 loop
         Left_Modes := [others => B_DC];
         Left_Y := [others => 0];
         Left_U := [others => 0];
         Left_V := [others => 0];
         Left_DC := 0;
         for MX in 0 .. Mbs_W - 1 loop
            Read_Macroblock (MX, MY, Parts (MY mod Num_Parts));
            if Parts (MY mod Num_Parts).Eof then
               Result := Truncated;
               return;
            end if;
         end loop;
         if P0.Eof then
            Result := Truncated;
            return;
         end if;
      end loop;

      if Filter_Type > 0 then
         for MY in 0 .. Mbs_H - 1 loop
            for MX in 0 .. Mbs_W - 1 loop
               Filter_Macroblock (MX, MY);
            end loop;
         end loop;
      end if;

      Write_RGB;
   end Decode;

end Pictura.WebP.Lossy;
