package body Pictura.GIF with SPARK_Mode is

   Table_Size : constant := 4096;   --  GIF's codes are at most 12 bits

   subtype Code is Natural range 0 .. Table_Size - 1;

   type Code_Links is array (Code) of Code;
   type Code_Bytes is array (Code) of Byte;
   type Code_Lengths is array (Code) of Natural range 0 .. Table_Size;

   --  Powers of two, looked up rather than computed, for the prover.
   type Powers is array (0 .. 12) of Positive;
   Power : constant Powers := [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096];

   --  The bits read and not yet used. Modular: adding a byte above them
   --  cannot overflow (at most 19 are held).
   type Bits is mod 2**32;
   type Bit_Powers is array (0 .. 19) of Bits;
   Bit_Power : constant Bit_Powers := [for K in 0 .. 19 => 2**K];

   --  A colour table's entries from the size in a packed byte's low 3 bits.
   function Entries (Packed : Byte) return Natural is (Power (Natural (Packed mod 8) + 1))
   with Post => Entries'Result in 2 .. 256;

   function Word (Data : Byte_Array; At_Index : Natural) return Natural is
     (Natural (Data (At_Index)) + 256 * Natural (Data (At_Index + 1)))
   with Pre  => At_Index in Data'Range and then At_Index < Data'Last,
        Post => Word'Result < 2**16;

   --  Where the first image is, and what draws it.
   type Layout is record
      H             : Header;
      Palette       : Natural := 0;   --  the index in Data of the colour table used
      Colours       : Natural := 0;   --  its entries, 0 when there is none
      Clear_Index   : Natural := 0;   --  the transparent colour, when H.Transparent
      Min_Code_Size : Natural := 2;
      Data_Start    : Natural := 0;   --  the first sub-block of the image's data
   end record;

   function Fits (L : Layout; Data : Byte_Array) return Boolean is
     (Valid (L.H) and then L.Min_Code_Size in 1 .. 8 and then L.Colours <= 256
      and then (L.Colours = 0
                or else (L.Palette >= Data'First
                         and then L.Palette <= Data'Last
                         and then Long_Long_Integer (L.Palette) + 3 * Long_Long_Integer (L.Colours) - 1
                                  <= Long_Long_Integer (Data'Last)))
      and then L.Data_Start >= Data'First)
   with Pre => Data'Last <= Max_Input;

   --  Past one run of sub-blocks (a length byte, that many bytes, until a
   --  length of 0): Pos is left after the 0.
   procedure Skip_Sub_Blocks (Data : Byte_Array; Pos : in out Natural; Result : out Status)
   with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1,
        Post => Pos > Pos'Old and then (if Result = Ok then Pos >= Data'First and then Pos <= Data'Last + 1)
   is
   begin
      loop
         pragma Loop_Invariant (Pos >= Pos'Loop_Entry and then Pos <= Data'Last + 257);
         pragma Loop_Invariant (Pos > Pos'Loop_Entry or else Pos = Pos'Loop_Entry);
         pragma Loop_Variant (Increases => Pos);
         if Pos > Data'Last then
            Result := Truncated;
            Pos := Pos + 1;   --  past the end: the caller stops
            return;
         end if;
         declare
            L : constant Natural := Natural (Data (Pos));
         begin
            if L = 0 then
               Pos := Pos + 1;
               Result := Ok;
               return;
            end if;
            Pos := Pos + L + 1;
         end;
      end loop;
   end Skip_Sub_Blocks;

   --  The screen, the colour tables and the extensions, up to the first
   --  image's data.
   procedure Scan (Data : Byte_Array; L : out Layout; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Fits (L, Data))
   is
      Pos : Natural;
   begin
      L := (others => <>);
      if Data'Length < 13 then
         Result := Truncated;
         return;
      end if;
      if Data (Data'First) /= Character'Pos ('G') or else Data (Data'First + 1) /= Character'Pos ('I')
        or else Data (Data'First + 2) /= Character'Pos ('F') or else Data (Data'First + 3) /= Character'Pos ('8')
        or else Data (Data'First + 4) not in Character'Pos ('7') | Character'Pos ('9')
        or else Data (Data'First + 5) /= Character'Pos ('a')
      then
         Result := Malformed;
         return;
      end if;
      declare
         Screen_W : constant Natural := Word (Data, Data'First + 6);
         Screen_H : constant Natural := Word (Data, Data'First + 8);
         Packed   : constant Byte := Data (Data'First + 10);
      begin
         L.H.Width := Screen_W;
         L.H.Height := Screen_H;
         Pos := Data'First + 13;
         if Packed >= 128 then   --  a global colour table
            L.Colours := Entries (Packed);
            L.Palette := Pos;
            if Long_Long_Integer (Pos) + 3 * Long_Long_Integer (L.Colours) - 1 > Long_Long_Integer (Data'Last) then
               Result := Truncated;
               return;
            end if;
            Pos := Pos + 3 * L.Colours;
         end if;
      end;

      --  Extensions until the first image's descriptor.
      loop
         pragma Loop_Invariant (Pos >= Data'First and then Pos <= Data'Last + 1);
         pragma Loop_Invariant
           (L.Colours <= 256
            and then (L.Colours = 0
                      or else (L.Palette >= Data'First and then L.Palette <= Data'Last
                               and then Long_Long_Integer (L.Palette) + 3 * Long_Long_Integer (L.Colours) - 1
                                        <= Long_Long_Integer (Data'Last))));
         pragma Loop_Variant (Increases => Pos);
         if Pos > Data'Last then
            Result := Truncated;
            return;
         end if;
         case Data (Pos) is
            when 16#21# =>   --  an extension: its label, then sub-blocks
               if Pos + 1 > Data'Last then
                  Result := Truncated;
                  return;
               end if;
               --  A Graphic Control Extension: 4 bytes, the flags first.
               if Data (Pos + 1) = 16#F9# and then Pos + 6 <= Data'Last and then Data (Pos + 2) = 4 then
                  L.H.Transparent := Data (Pos + 3) mod 2 = 1;
                  L.Clear_Index := Natural (Data (Pos + 6));
               end if;
               Pos := Pos + 2;
               Skip_Sub_Blocks (Data, Pos, Result);
               if Result /= Ok then
                  return;
               end if;
            when 16#2C# =>   --  the first image's descriptor
               exit;
            when 16#3B# =>   --  the trailer, before any image
               Result := Malformed;
               return;
            when others =>
               Result := Malformed;
               return;
         end case;
      end loop;

      if Pos > Data'Last - 10 then
         Result := Truncated;
         return;
      end if;
      declare
         Packed : constant Byte := Data (Pos + 9);
      begin
         L.H.Left := Word (Data, Pos + 1);
         L.H.Top := Word (Data, Pos + 3);
         L.H.Image_Width := Word (Data, Pos + 5);
         L.H.Image_Height := Word (Data, Pos + 7);
         L.H.Interlaced := (Packed / 64) mod 2 = 1;
         Pos := Pos + 10;
         if Packed >= 128 then   --  a local colour table, used in place of the global one
            L.Colours := Entries (Packed);
            L.Palette := Pos;
            if Long_Long_Integer (Pos) + 3 * Long_Long_Integer (L.Colours) - 1 > Long_Long_Integer (Data'Last) then
               Result := Truncated;
               return;
            end if;
            Pos := Pos + 3 * L.Colours;
         end if;
      end;
      if Pos > Data'Last then
         Result := Truncated;
         return;
      end if;
      L.Min_Code_Size := Natural (Data (Pos));
      L.Data_Start := Pos + 1;
      if L.Min_Code_Size not in 1 .. 8 then
         L.Min_Code_Size := 2;
         Result := (if Natural (Data (Pos)) in 9 .. 11 then Unsupported else Malformed);
         return;
      end if;

      --  The screen grows to hold the first image (a screen of 0 by 0, which
      --  some encoders write, is the case where it is all image), as Pillow
      --  and Chromium read it: none of the picture is lost.
      L.H.Width := Natural'Max (L.H.Width, L.H.Left + L.H.Image_Width);
      L.H.Height := Natural'Max (L.H.Height, L.H.Top + L.H.Image_Height);
      if L.H.Width = 0 or else L.H.Height = 0 then
         Result := Malformed;
         return;
      end if;
      if L.H.Width > Max_Side or else L.H.Height > Max_Side
        or else Long_Long_Integer (L.H.Width) * Long_Long_Integer (L.H.Height) > Max_Pixels
        or else Long_Long_Integer (L.H.Image_Width) * Long_Long_Integer (L.H.Image_Height) > Max_Pixels
      then
         Result := Too_Large;
         return;
      end if;
      Result := Ok;
   end Scan;

   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status) is
      L : Layout;
   begin
      Scan (Data, L, Result);
      H := L.H;
   end Read_Header;

   procedure Decode
     (Data   : Byte_Array;
      Image  : in out Byte_Array;
      H      : out Header;
      Result : out Status)
   is
      L : Layout;
   begin
      Scan (Data, L, Result);
      H := L.H;
      if Result /= Ok then
         return;
      end if;
      if Image'Length < Image_Size (H) then
         Result := Too_Small;
         return;
      end if;

      --  The screen is transparent until drawn on.
      for I in Image'First .. Image'First + Image_Size (H) - 1 loop
         Image (I) := 0;
      end loop;

      declare
         subtype Side is Natural range 0 .. Max_Side;
         Min_Size   : constant Natural range 1 .. 8 := L.Min_Code_Size;
         Clear_Code : constant Natural range 2 .. 256 := Power (Min_Size);
         End_Code   : constant Natural := Clear_Code + 1;
         Screen_W   : constant Side := H.Width;
         Screen_H   : constant Side := H.Height;
         Left       : constant Side := H.Left;
         Top        : constant Side := H.Top;
         Image_W    : constant Side := H.Image_Width;
         Image_H    : constant Side := H.Image_Height;
         Total      : constant Natural range 0 .. Max_Pixels := Image_W * Image_H;
         Colours    : constant Natural range 0 .. 256 := L.Colours;
         Palette    : constant Natural := L.Palette;
         Clear_Index : constant Natural := L.Clear_Index;
         Interlaced : constant Boolean := H.Interlaced;
         See_Through : constant Boolean := H.Transparent;

         --  Each entry is its prefix entry and one more byte.
         Prefix : Code_Links := [others => 0];
         Last   : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
         First  : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
         Length : Code_Lengths := [for I in Code => (if I < Clear_Code then 1 else 0)];

         Next_Free : Natural range 0 .. Table_Size := Clear_Code + 2;
         Width     : Natural range 2 .. 12 := Min_Size + 1;
         Old       : Integer := -1;   --  the code before, -1 after a Clear

         --  The bits, low first, across the sub-blocks.
         Pos        : Natural := L.Data_Start;
         Block_Left : Natural range 0 .. 255 := 0;   --  bytes left in the sub-block being read
         Ended      : Boolean := False;              --  its length-0 sub-block was reached
         Acc        : Bits := 0;                     --  bits read, not yet used
         Acc_Bits   : Natural range 0 .. 19 := 0;

         P : Natural range 0 .. Max_Pixels + Table_Size := 0;   --  the pixels given so far

         --  The row of the screen the image's R'th row of data is, as
         --  interlacing orders them: every 8th from 0, every 8th from 4,
         --  every 4th from 2, every 2nd from 1.
         function Row_Of (R : Natural) return Natural
         with Pre => R < Image_H
         is
            Pass_1 : constant Natural := (Image_H + 7) / 8;
            Pass_2 : constant Natural := (Image_H + 3) / 8;
            Pass_3 : constant Natural := (Image_H + 1) / 4;
         begin
            if not Interlaced then
               return R;
            elsif R < Pass_1 then
               return 8 * R;
            elsif R < Pass_1 + Pass_2 then
               return 4 + 8 * (R - Pass_1);
            elsif R < Pass_1 + Pass_2 + Pass_3 then
               return 2 + 4 * (R - Pass_1 - Pass_2);
            else
               return 1 + 2 * (R - Pass_1 - Pass_2 - Pass_3);
            end if;
         end Row_Of;

         --  Pixel N of the image, colour Index, put on the screen.
         procedure Put (N : Natural; Index : Byte)
         with Pre => Image_W > 0
         is
         begin
            if N >= Total then
               return;   --  past the image: data a decoder ignores
            end if;
            declare
               Column : constant Natural := N mod Image_W;
               Row    : constant Natural := N / Image_W;
            begin
               if Row >= Image_H then
                  return;   --  cannot be: N < Total
               end if;
               declare
                  X   : constant Long_Long_Integer := Long_Long_Integer (Left) + Long_Long_Integer (Column);
                  Y   : constant Long_Long_Integer := Long_Long_Integer (Top) + Long_Long_Integer (Row_Of (Row));
                  C   : constant Natural := Natural (Index);
                  Off : Long_Long_Integer;
               begin
                  if X >= Long_Long_Integer (Screen_W) or else Y >= Long_Long_Integer (Screen_H) or else Y > 2**20 then
                     return;   --  outside the screen
                  end if;
                  Off := Long_Long_Integer (Image'First) + 4 * (Y * Long_Long_Integer (Screen_W) + X);
                  if Off + 3 > Long_Long_Integer (Image'Last) then
                     return;   --  cannot be: Image holds the screen
                  end if;
                  declare
                     At_Pixel : constant Natural := Natural (Off);
                  begin
                     if See_Through and then C = Clear_Index then
                        null;   --  stays transparent
                     elsif C < Colours then
                        declare
                           Entry_At : constant Long_Long_Integer :=
                             Long_Long_Integer (Palette) + 3 * Long_Long_Integer (C);
                        begin
                           if Entry_At >= Long_Long_Integer (Data'First)
                             and then Entry_At + 2 <= Long_Long_Integer (Data'Last)
                           then
                              Image (At_Pixel) := Data (Natural (Entry_At));
                              Image (At_Pixel + 1) := Data (Natural (Entry_At) + 1);
                              Image (At_Pixel + 2) := Data (Natural (Entry_At) + 2);
                           end if;
                           Image (At_Pixel + 3) := 255;
                        end;
                     else
                        Image (At_Pixel + 3) := 255;   --  past the colour table: black
                     end if;
                  end;
               end;
            end;
         end Put;

         --  Entry C's bytes, pixels P onwards; P moves past them.
         procedure Emit (C : Code)
         with Pre  => Image_W > 0 and then P < Total and then Length (C) in 1 .. Table_Size,
              Post => P <= Max_Pixels + Table_Size
         is
            Len : constant Natural range 1 .. Table_Size := Length (C);
            E   : Code := C;
         begin
            --  The entry's bytes are found last first: walk back from its end.
            for K in reverse 0 .. Len - 1 loop
               Put (P + K, Last (E));
               E := Prefix (E);
            end loop;
            P := P + Len;
         end Emit;

         --  The next code, Width bits: Got is False when the data has ended.
         procedure Next_Code (C : out Natural; Got : out Boolean)
         with Pre  => Data'Last <= Max_Input and then Acc_Bits < 12 and then Pos >= Data'First,
              Post => C < Table_Size and then Acc_Bits < 12 and then Pos >= Data'First
         is
         begin
            C := 0;
            Got := False;
            while Acc_Bits < Width loop
               pragma Loop_Invariant (Acc_Bits < Width and then Pos >= Data'First);
               pragma Loop_Invariant (Width = Width'Loop_Entry);
               pragma Loop_Variant (Increases => Acc_Bits);
               if Ended then
                  return;
               end if;
               if Block_Left = 0 then
                  if Pos > Data'Last then
                     Ended := True;
                     return;
                  end if;
                  Block_Left := Natural (Data (Pos));
                  Pos := Pos + 1;
                  if Block_Left = 0 then
                     Ended := True;
                     return;
                  end if;
               end if;
               if Pos > Data'Last then
                  Ended := True;
                  return;
               end if;
               Acc := Acc + Bits (Data (Pos)) * Bit_Power (Acc_Bits);
               Acc_Bits := Acc_Bits + 8;
               Block_Left := Block_Left - 1;
               Pos := Pos + 1;
            end loop;
            C := Natural (Acc mod Bit_Power (Width));
            Acc := Acc / Bit_Power (Width);
            Acc_Bits := Acc_Bits - Width;
            Got := True;
         end Next_Code;
      begin
         Result := Ok;
         if Total = 0 then
            return;
         end if;
         while P < Total loop
            pragma Loop_Invariant (Acc_Bits < 12 and then Pos >= Data'First);
            pragma Loop_Invariant (Next_Free in Clear_Code + 2 .. Table_Size);
            pragma Loop_Invariant (Old in -1 .. Next_Free - 1);
            pragma Loop_Invariant (for all K in 0 .. Clear_Code - 1 => Length (K) = 1);
            pragma Loop_Invariant (Old < 0 or else Length (Old) >= 1);
            declare
               C   : Natural;
               Got : Boolean;
            begin
               Next_Code (C, Got);
               if not Got then
                  Result := Truncated;
                  exit;
               end if;
               if C = Clear_Code then
                  Next_Free := Clear_Code + 2;
                  Width := Min_Size + 1;
                  Old := -1;
               elsif C = End_Code then
                  Result := Truncated;   --  the image ends before its last pixel
                  exit;
               elsif Old < 0 then
                  if C >= Clear_Code then
                     Result := Malformed;
                     exit;
                  end if;
                  Emit (C);
                  Old := C;
               elsif C > Next_Free then
                  Result := Malformed;
                  exit;
               else
                  if Next_Free < Table_Size then
                     --  The new entry: the old one and the first byte of
                     --  this one (or, for the code being defined, of the old one).
                     declare
                        Head : constant Byte := (if C < Next_Free then First (C) else First (Old));
                     begin
                        if Length (Old) = Table_Size then
                           Result := Malformed;   --  cannot be: an entry is never longer than the table
                           exit;
                        end if;
                        Prefix (Next_Free) := Old;
                        Last (Next_Free) := Head;
                        First (Next_Free) := First (Old);
                        Length (Next_Free) := Length (Old) + 1;
                        Next_Free := Next_Free + 1;
                     end;
                     --  Wider once the table holds every code of this width
                     --  (no early change, unlike TIFF's).
                     if Width < 12 and then Next_Free = Power (Width) then
                        Width := Width + 1;
                     end if;
                  end if;
                  --  A full table takes no more entries until a Clear.
                  if Length (C) = 0 then
                     Result := Malformed;
                     exit;
                  end if;
                  Emit (C);
                  Old := C;
               end if;
            end;
         end loop;
      end;
   end Decode;

end Pictura.GIF;
