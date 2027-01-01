with Pictura.Fax_Codes; use Pictura.Fax_Codes;

package body Pictura.Fax with SPARK_Mode is

   type Colour is (White, Black);
   function Other (C : Colour) return Colour is (if C = White then Black else White);

   --  Input's bit Pos, counted from its first byte's high bit.
   function Bit (Input : Byte_Array; Pos : Natural) return Natural is
     (Natural ((Input (Input'First + Pos / 8) / 2 ** (7 - Pos mod 8)) mod 2))
   with Pre => Input'Length <= Max_Bytes and then Pos < Input'Length * 8;

   --  Pixel X of the row that starts at byte S; white outside Output.
   function Pixel (Output : Byte_Array; S, X : Natural) return Colour is
     (if S < Output'First or else S > Output'Last or else X / 8 > Output'Last - S then White
      elsif (Output (S + X / 8) / 2 ** (7 - X mod 8)) mod 2 = 1 then Black
      else White);

   --  Pixels From .. To - 1 of the row at S made black (the row starts white).
   procedure Paint_Black (Output : in out Byte_Array; S, From, To : Natural) is
   begin
      for X in From .. Integer'Max (From, To) - 1 loop
         if S >= Output'First and then S <= Output'Last and then X / 8 <= Output'Last - S then
            Output (S + X / 8) := Output (S + X / 8) or 2 ** (7 - X mod 8);
         end if;   --  else cannot be: the caller's sizes rule it out
      end loop;
   end Paint_Black;

   procedure Paint (Output : in out Byte_Array; S, From, To : Natural; C : Colour) is
   begin
      if C = Black then
         Paint_Black (Output, S, From, To);
      end if;
   end Paint;

   --  One run of colour C (make-up codes, then a terminating code), at most
   --  Width long.
   procedure Read_Run
     (Input  : Byte_Array;
      Pos    : in out Natural;
      C      : Colour;
      Width  : Positive;
      Run    : out Natural;
      Result : out Status)
   with Pre  => Input'Length <= Max_Bytes and then Width <= Max_Width and then Pos <= Input'Length * 8,
        Post => Pos <= Input'Length * 8 and then (if Result = Ok then Run <= Width)
   is
      Total : constant Natural := Input'Length * 8;
      Sum   : Natural := 0;
   begin
      Run := 0;
      for Piece in 1 .. Max_Width / 64 + 2 loop
         pragma Loop_Invariant (Pos <= Total and then Sum <= Width);
         declare
            Acc   : Natural range 0 .. 2**Max_Length - 1 := 0;   --  the bits read: never more than 13
            Found : Boolean := False;
            Value : Natural := 0;
         begin
            for L in Code_Length loop
               pragma Loop_Invariant (Pos <= Total and then Value <= 2560);
               if Pos >= Total then
                  Result := Truncated;
                  return;
               end if;
               Acc := (Acc * 2 + Bit (Input, Pos)) mod 2**Max_Length;   --  changes nothing: L <= 13
               Pos := Pos + 1;
               declare
                  First : constant Natural := (if C = White then White_First (L) else Black_First (L));
                  Last  : constant Natural := (if C = White then White_Last (L) else Black_Last (L));
               begin
                  for I in First .. Last loop
                     if I in Code_Table'Range then
                        declare
                           E : constant Code_Entry := (if C = White then White_Codes (I) else Black_Codes (I));
                        begin
                           if E.Code = Acc then
                              Value := E.Run;
                              Found := True;
                              exit;
                           end if;
                        end;
                     end if;
                  end loop;
               end;
               exit when Found;
            end loop;
            if not Found then
               Result := Malformed;   --  no code of this colour
               return;
            elsif Value > Width - Sum then
               Result := Malformed;   --  past the row
               return;
            end if;
            Sum := Sum + Value;
            if Value < 64 then
               Run := Sum;
               Result := Ok;
               return;
            end if;
         end;
      end loop;
      Result := Malformed;
   end Read_Run;

   type Mode_Kind is (Pass, Horizontal, V0, VR1, VR2, VR3, VL1, VL2, VL3, Extension, EOL_Mark);

   --  A two-dimensional mode code (T.4 table 4). Seven zeros are an EOL's
   --  start, left for the caller.
   procedure Read_Mode
     (Input : Byte_Array; Pos : in out Natural; M : out Mode_Kind; Result : out Status)
   with Pre  => Input'Length <= Max_Bytes and then Pos <= Input'Length * 8,
        Post => Pos <= Input'Length * 8
   is
      Total : constant Natural := Input'Length * 8;
      Zeros : Natural := 0;
   begin
      M := EOL_Mark;
      loop
         pragma Loop_Invariant (Pos <= Total and then Zeros <= 6);
         if Pos >= Total then
            Result := Truncated;
            return;
         end if;
         exit when Bit (Input, Pos) = 1;
         Pos := Pos + 1;
         Zeros := Zeros + 1;
         if Zeros = 7 then
            Result := Ok;
            return;
         end if;
      end loop;
      Pos := Pos + 1;   --  the 1
      if Zeros in 1 | 4 | 5 then
         if Pos >= Total then
            Result := Truncated;
            return;
         end if;
         declare
            Up : constant Boolean := Bit (Input, Pos) = 1;
         begin
            Pos := Pos + 1;
            M := (case Zeros is
                     when 1 => (if Up then VR1 else VL1),
                     when 4 => (if Up then VR2 else VL2),
                     when others => (if Up then VR3 else VL3));
         end;
      else
         M := (case Zeros is
                  when 0 => V0,
                  when 2 => Horizontal,
                  when 3 => Pass,
                  when others => Extension);
      end if;
      Result := Ok;
   end Read_Mode;

   --  One-dimensional row: runs of white and black in turn, from white.
   procedure Row_1D
     (Input  : Byte_Array;
      Pos    : in out Natural;
      Output : in out Byte_Array;
      S      : Natural;
      Width  : Positive;
      Result : out Status)
   with Pre  => Input'Length <= Max_Bytes and then Width <= Max_Width and then Pos <= Input'Length * 8,
        Post => Pos <= Input'Length * 8
   is
      X : Natural := 0;
      C : Colour := White;
      R : Natural;
   begin
      for Step in 1 .. 2 * Width + 2 loop
         pragma Loop_Invariant (Pos <= Input'Length * 8 and then X <= Width);
         exit when X >= Width;
         Read_Run (Input, Pos, C, Width, R, Result);
         if Result /= Ok then
            return;
         elsif R > Width - X then
            Result := Malformed;
            return;
         end if;
         Paint (Output, S, X, X + R, C);
         X := X + R;
         C := Other (C);
      end loop;
      Result := (if X >= Width then Ok else Malformed);
   end Row_1D;

   --  Two-dimensional row, against the row above (at P; all white when
   --  there is none).
   procedure Row_2D
     (Input    : Byte_Array;
      Pos      : in out Natural;
      Output   : in out Byte_Array;
      S, P     : Natural;
      Has_Prev : Boolean;
      Width    : Positive;
      Result   : out Status)
   with Pre  => Input'Length <= Max_Bytes and then Width <= Max_Width and then Pos <= Input'Length * 8,
        Post => Pos <= Input'Length * 8
   is
      function Ref (X : Integer) return Colour is
        (if not Has_Prev or else X < 0 or else X >= Width then White else Pixel (Output, P, X));

      --  b1: the first change on the row above, past A0, to the colour
      --  that is not C; Width when there is none.
      function Find_B1 (A0 : Integer; C : Colour) return Natural
      with Pre => Width <= Max_Width and then A0 in -1 .. Width, Post => Find_B1'Result <= Width
      is
      begin
         for X in Natural'Max (A0 + 1, 0) .. Width - 1 loop
            if Ref (X) /= C and then Ref (X - 1) = C then
               return X;
            end if;
         end loop;
         return Width;
      end Find_B1;

      --  The next change on the row above, from From; Width when none.
      function Find_Next (From : Natural) return Natural
      with Pre => Width <= Max_Width, Post => Find_Next'Result <= Natural'Max (Width, From)
      is
      begin
         for X in From .. Width - 1 loop
            if Ref (X) /= Ref (X - 1) then
               return X;
            end if;
         end loop;
         return Natural'Max (Width, From);
      end Find_Next;

      A0 : Integer := -1;
      C  : Colour := White;
      M  : Mode_Kind;
   begin
      for Step in 1 .. 2 * Width + 4 loop
         pragma Loop_Invariant (Pos <= Input'Length * 8 and then A0 in -1 .. Width);
         exit when A0 >= Width;
         Read_Mode (Input, Pos, M, Result);
         if Result /= Ok then
            return;
         end if;
         declare
            Start : constant Natural := Natural'Max (A0, 0);
         begin
            case M is
               when Pass =>
                  declare
                     B1 : constant Natural := Find_B1 (A0, C);
                     B2 : constant Natural := (if B1 >= Width then Width else Natural'Min (Width, Find_Next (B1 + 1)));
                  begin
                     if B2 < Start then
                        Result := Malformed;
                        return;
                     end if;
                     Paint (Output, S, Start, B2, C);
                     A0 := B2;
                  end;
               when Horizontal =>
                  declare
                     R1, R2 : Natural;
                  begin
                     Read_Run (Input, Pos, C, Width, R1, Result);
                     if Result /= Ok then
                        return;
                     end if;
                     Read_Run (Input, Pos, Other (C), Width, R2, Result);
                     if Result /= Ok then
                        return;
                     elsif R1 > Width - Start or else R2 > Width - Start - R1 then
                        Result := Malformed;
                        return;
                     end if;
                     Paint (Output, S, Start, Start + R1, C);
                     Paint (Output, S, Start + R1, Start + R1 + R2, Other (C));
                     A0 := Start + R1 + R2;
                  end;
               when V0 | VR1 | VR2 | VR3 | VL1 | VL2 | VL3 =>
                  declare
                     K  : constant Integer :=
                       (case M is when VR1 => 1, when VR2 => 2, when VR3 => 3,
                                  when VL1 => -1, when VL2 => -2, when VL3 => -3, when others => 0);
                     A1 : constant Integer := Find_B1 (A0, C) + K;
                  begin
                     if A1 < Start or else A1 > Width then
                        Result := Malformed;
                        return;
                     end if;
                     Paint (Output, S, Start, A1, C);
                     A0 := A1;
                     C := Other (C);
                  end;
               when Extension =>
                  Result := Unsupported;   --  uncompressed mode
                  return;
               when EOL_Mark =>
                  Result := Malformed;     --  the row ends early
                  return;
            end case;
         end;
      end loop;
      Result := (if A0 >= Width then Ok else Malformed);
   end Row_2D;

   --  An EOL (eleven or more zeros, then a one) if one is next: passed over,
   --  Found. Otherwise Pos is left where it was.
   procedure Skip_EOL (Input : Byte_Array; Pos : in out Natural; Found : out Boolean)
   with Pre  => Input'Length <= Max_Bytes and then Pos <= Input'Length * 8,
        Post => Pos <= Input'Length * 8
   is
      Total : constant Natural := Input'Length * 8;
      Q     : Natural := Pos;
   begin
      while Q < Total and then Bit (Input, Q) = 0 loop
         pragma Loop_Invariant (Q in Pos .. Total - 1);
         pragma Loop_Variant (Increases => Q);
         Q := Q + 1;
      end loop;
      Found := Q - Pos >= 11 and then Q < Total;
      if Found then
         Pos := Q + 1;
      end if;
   end Skip_EOL;

   procedure Decompress
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Width    : Positive;
      Rows     : Natural;
      Mode     : Coding;
      Two_D    : Boolean;
      Produced : out Natural;
      Result   : out Status)
   is
      Total : constant Natural := Input'Length * 8;
      RB    : constant Positive := Row_Bytes (Width);
      Pos   : Natural := 0;
      Start : Natural := Output'First;
   begin
      Produced := 0;
      Result := Ok;
      for R in 1 .. Rows loop
         pragma Loop_Invariant (Pos <= Total and then Start >= Output'First and then Produced <= Output'Length);
         if Start > Output'Last or else RB - 1 > Output'Last - Start then
            Result := Too_Small;   --  cannot be: the precondition rules it out
            return;
         end if;
         for I in Start .. Start + RB - 1 loop
            Output (I) := 0;
         end loop;
         declare
            Has_Prev : constant Boolean := R > 1 and then Start - Output'First >= RB;
            Prev     : constant Natural := (if Has_Prev then Start - RB else Start);
         begin
            case Mode is
               when Huffman_RLE =>
                  --  Each row from a byte.
                  Pos := Natural'Min (Total, (Pos + 7) / 8 * 8);
                  Row_1D (Input, Pos, Output, Start, Width, Result);
               when Group_3 =>
                  declare
                     EOL : Boolean;
                  begin
                     Skip_EOL (Input, Pos, EOL);
                     if not Two_D then
                        Row_1D (Input, Pos, Output, Start, Width, Result);
                     elsif not EOL then
                        Result := Malformed;   --  2D needs the EOL and its tag bit
                     elsif Pos >= Total then
                        Result := Truncated;
                     else
                        declare
                           One_D : constant Boolean := Bit (Input, Pos) = 1;
                        begin
                           Pos := Pos + 1;
                           if One_D then
                              Row_1D (Input, Pos, Output, Start, Width, Result);
                           else
                              Row_2D (Input, Pos, Output, Start, Prev, Has_Prev, Width, Result);
                           end if;
                        end;
                     end if;
                  end;
               when Group_4 =>
                  Row_2D (Input, Pos, Output, Start, Prev, Has_Prev, Width, Result);
            end case;
         end;
         if Result /= Ok then
            return;
         end if;
         Start := Start + RB;
         Produced := Start - Output'First;
      end loop;
   end Decompress;

end Pictura.Fax;
