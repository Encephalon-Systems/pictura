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

   --  One image of the file: where it is on the screen, and what draws it.
   type Image_Layout is record
      Left, Top     : Natural := 0;
      Width, Height : Natural := 0;
      Interlaced    : Boolean := False;
      Transparent   : Boolean := False;
      Clear_Index   : Natural := 0;   --  the transparent colour, when Transparent
      Disposal      : Disposal_Method := None;
      Delay_Time    : Natural := 0;
      Palette       : Natural := 0;   --  the index in Data of the colour table used
      Colours       : Natural := 0;   --  its entries, 0 when there is none
      Min_Code_Size : Natural := 2;
      Data_Start    : Natural := 0;   --  the first sub-block of the image's data
   end record;

   --  A colour table of Colours entries at Palette lies within Data.
   function Table_Fits (Palette, Colours : Natural; Data : Byte_Array) return Boolean is
     (Colours <= 256
      and then (Colours = 0
                or else (Palette >= Data'First
                         and then Palette <= Data'Last
                         and then Long_Long_Integer (Palette) + 3 * Long_Long_Integer (Colours) - 1
                                  <= Long_Long_Integer (Data'Last))))
   with Pre => Data'Last <= Max_Input;

   function Fits (I : Image_Layout; Data : Byte_Array) return Boolean is
     (I.Left < Max_Side and then I.Top < Max_Side
      and then I.Width < Max_Side and then I.Height < Max_Side
      and then Long_Long_Integer (I.Width) * Long_Long_Integer (I.Height) <= Max_Pixels
      and then I.Min_Code_Size in 1 .. 8
      and then Table_Fits (I.Palette, I.Colours, Data)
      and then I.Data_Start >= Data'First)
   with Pre => Data'Last <= Max_Input;

   --  The method from a Graphic Control Extension's flags (bits 2 to 4).
   function Method (Flags : Byte) return Disposal_Method is
     (case (Flags / 4) mod 8 is
         when 1 => Keep,
         when 2 => Clear,
         when 3 => Restore,
         when others => None);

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

   --  The signature, the logical screen and the global colour table. Next
   --  is the first block after them.
   procedure Scan_Screen
     (Data    : Byte_Array;
      Width   : out Natural;
      Height  : out Natural;
      Palette : out Natural;
      Colours : out Natural;
      Next    : out Natural;
      Result  : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => Width < 2**16 and then Height < 2**16
                and then (if Result = Ok
                          then Table_Fits (Palette, Colours, Data)
                               and then Next >= Data'First and then Next <= Data'Last + 1)
   is
   begin
      Width := 0;
      Height := 0;
      Palette := 0;
      Colours := 0;
      Next := 0;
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
      Width := Word (Data, Data'First + 6);
      Height := Word (Data, Data'First + 8);
      Next := Data'First + 13;
      declare
         Packed : constant Byte := Data (Data'First + 10);
      begin
         if Packed >= 128 then   --  a global colour table
            Colours := Entries (Packed);
            Palette := Next;
            if Long_Long_Integer (Next) + 3 * Long_Long_Integer (Colours) - 1 > Long_Long_Integer (Data'Last) then
               Colours := 0;
               Result := Truncated;
               return;
            end if;
            Next := Next + 3 * Colours;
         end if;
      end;
      Result := Ok;
   end Scan_Screen;

   --  From the block at Pos: the extensions up to the next image, its
   --  descriptor and colour table (Global_* when it has none of its own).
   --  Ended is True, and I is not read, when the trailer (At_Trailer) or
   --  the end of the data comes first. A NETSCAPE2.0 extension sets Loops.
   procedure Scan_Image
     (Data           : Byte_Array;
      Pos            : Natural;
      Global_Palette : Natural;
      Global_Colours : Natural;
      I              : out Image_Layout;
      Loops          : in out Natural;
      Ended          : out Boolean;
      At_Trailer     : out Boolean;
      Result         : out Status)
   with Pre  => Data'Last <= Max_Input and then Pos >= Data'First and then Pos <= Data'Last + 1
                and then Table_Fits (Global_Palette, Global_Colours, Data),
        Post => (if Result = Ok and then not Ended then Fits (I, Data))
   is
      P : Natural := Pos;
   begin
      I := (others => <>);
      I.Palette := Global_Palette;
      I.Colours := Global_Colours;
      Ended := False;
      At_Trailer := False;

      --  Extensions until the image's descriptor.
      loop
         pragma Loop_Invariant (P >= Data'First and then P <= Data'Last + 1);
         pragma Loop_Invariant (Table_Fits (I.Palette, I.Colours, Data));
         pragma Loop_Variant (Increases => P);
         if P > Data'Last then
            Ended := True;
            Result := Ok;
            return;
         end if;
         case Data (P) is
            when 16#21# =>   --  an extension: its label, then sub-blocks
               if P + 1 > Data'Last then
                  Result := Truncated;
                  return;
               end if;
               --  A Graphic Control Extension: 4 bytes, the flags first.
               if Data (P + 1) = 16#F9# and then P + 6 <= Data'Last and then Data (P + 2) = 4 then
                  I.Transparent := Data (P + 3) mod 2 = 1;
                  I.Disposal := Method (Data (P + 3));
                  I.Delay_Time := Word (Data, P + 4);
                  I.Clear_Index := Natural (Data (P + 6));
               end if;
               --  NETSCAPE2.0 (or ANIMEXTS1.0): sub-block 1 is the loop count.
               if Data (P + 1) = 16#FF# and then P + 18 <= Data'Last and then Data (P + 2) = 11
                 and then Data (P + 14) = 3 and then Data (P + 15) = 1
                 and then ((Data (P + 3) = Character'Pos ('N') and then Data (P + 4) = Character'Pos ('E')
                            and then Data (P + 5) = Character'Pos ('T') and then Data (P + 6) = Character'Pos ('S')
                            and then Data (P + 7) = Character'Pos ('C') and then Data (P + 8) = Character'Pos ('A')
                            and then Data (P + 9) = Character'Pos ('P') and then Data (P + 10) = Character'Pos ('E')
                            and then Data (P + 11) = Character'Pos ('2') and then Data (P + 12) = Character'Pos ('.')
                            and then Data (P + 13) = Character'Pos ('0'))
                           or else
                           (Data (P + 3) = Character'Pos ('A') and then Data (P + 4) = Character'Pos ('N')
                            and then Data (P + 5) = Character'Pos ('I') and then Data (P + 6) = Character'Pos ('M')
                            and then Data (P + 7) = Character'Pos ('E') and then Data (P + 8) = Character'Pos ('X')
                            and then Data (P + 9) = Character'Pos ('T') and then Data (P + 10) = Character'Pos ('S')
                            and then Data (P + 11) = Character'Pos ('1') and then Data (P + 12) = Character'Pos ('.')
                            and then Data (P + 13) = Character'Pos ('0')))
               then
                  declare
                     Count : constant Natural := Word (Data, P + 16);
                  begin
                     Loops := (if Count = 0 then 0 else Count + 1);
                  end;
               end if;
               P := P + 2;
               Skip_Sub_Blocks (Data, P, Result);
               if Result /= Ok then
                  return;
               end if;
            when 16#2C# =>   --  the image's descriptor
               exit;
            when 16#3B# =>   --  the trailer
               Ended := True;
               At_Trailer := True;
               Result := Ok;
               return;
            when others =>
               Result := Malformed;
               return;
         end case;
      end loop;

      if P > Data'Last - 10 then
         Result := Truncated;
         return;
      end if;
      declare
         Packed : constant Byte := Data (P + 9);
      begin
         I.Left := Word (Data, P + 1);
         I.Top := Word (Data, P + 3);
         I.Width := Word (Data, P + 5);
         I.Height := Word (Data, P + 7);
         I.Interlaced := (Packed / 64) mod 2 = 1;
         P := P + 10;
         if Packed >= 128 then   --  a local colour table, used in place of the global one
            if Long_Long_Integer (P) + 3 * Long_Long_Integer (Entries (Packed)) - 1 > Long_Long_Integer (Data'Last)
            then
               Result := Truncated;
               return;
            end if;
            I.Colours := Entries (Packed);
            I.Palette := P;
            P := P + 3 * I.Colours;
         end if;
      end;
      if P > Data'Last then
         Result := Truncated;
         return;
      end if;
      I.Min_Code_Size := Natural (Data (P));
      I.Data_Start := P + 1;
      if I.Min_Code_Size not in 1 .. 8 then
         I.Min_Code_Size := 2;
         Result := (if Natural (Data (P)) in 9 .. 11 then Unsupported else Malformed);
         return;
      end if;
      if Long_Long_Integer (I.Width) * Long_Long_Integer (I.Height) > Max_Pixels then
         Result := Too_Large;
         return;
      end if;
      Result := Ok;
   end Scan_Image;

   --  The screen, and the first image, with the screen grown to hold it.
   procedure Scan (Data : Byte_Array; H : out Header; I : out Image_Layout; Result : out Status)
   with Pre  => Data'Last <= Max_Input,
        Post => (if Result = Ok then Valid (H) and then Fits (I, Data)
                   and then I.Left = H.Left and then I.Top = H.Top
                   and then I.Width = H.Image_Width and then I.Height = H.Image_Height)
   is
      W, Ht, Palette, Colours, Next : Natural;
      Loops      : Natural := 1;
      Ended      : Boolean;
      At_Trailer : Boolean;
   begin
      H := (others => <>);
      I := (others => <>);
      Scan_Screen (Data, W, Ht, Palette, Colours, Next, Result);
      if Result /= Ok then
         return;
      end if;
      pragma Warnings (GNATprove, Off, """Loops"" is set by",
                       Reason => "the loop count is the animation's to read, not the header's");
      Scan_Image (Data, Next, Palette, Colours, I, Loops, Ended, At_Trailer, Result);
      pragma Warnings (GNATprove, On, """Loops"" is set by");
      if Result /= Ok then
         return;
      end if;
      if Ended then   --  no image: the trailer, or the end of the data
         Result := (if At_Trailer then Malformed else Truncated);
         return;
      end if;
      H.Left := I.Left;
      H.Top := I.Top;
      H.Image_Width := I.Width;
      H.Image_Height := I.Height;
      H.Interlaced := I.Interlaced;
      H.Transparent := I.Transparent;

      --  The screen grows to hold the first image (a screen of 0 by 0, which
      --  some encoders write, is the case where it is all image), as Pillow
      --  and Chromium read it: none of the picture is lost.
      H.Width := Natural'Max (W, I.Left + I.Width);
      H.Height := Natural'Max (Ht, I.Top + I.Height);
      if H.Width = 0 or else H.Height = 0 then
         Result := Malformed;
         return;
      end if;
      if H.Width > Max_Side or else H.Height > Max_Side
        or else Long_Long_Integer (H.Width) * Long_Long_Integer (H.Height) > Max_Pixels
      then
         Result := Too_Large;
         return;
      end if;
      Result := Ok;
   end Scan;

   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status) is
      I : Image_Layout;
   begin
      pragma Warnings (GNATprove, Off, """I"" is set by", Reason => "the header is all that is asked for");
      Scan (Data, H, I, Result);
      pragma Warnings (GNATprove, On, """I"" is set by");
   end Read_Header;

   --  Image I's pixels drawn on a screen of Width by Height in Image: a
   --  pixel of the transparent colour leaves what is under it, and what
   --  falls outside the screen is dropped.
   procedure Draw
     (Data   : Byte_Array;
      I      : Image_Layout;
      Width  : Natural;
      Height : Natural;
      Image  : in out Byte_Array;
      Result : out Status)
   with Pre => Data'Last <= Max_Input and then Fits (I, Data)
               and then Width in 1 .. Max_Side and then Height in 1 .. Max_Side
               and then Image'Last < Natural'Last
   is
   begin
      declare
         subtype Side is Natural range 0 .. Max_Side;
         Min_Size   : constant Natural range 1 .. 8 := I.Min_Code_Size;
         Clear_Code : constant Natural range 2 .. 256 := Power (Min_Size);
         End_Code   : constant Natural := Clear_Code + 1;
         Screen_W   : constant Side := Width;
         Screen_H   : constant Side := Height;
         Left       : constant Side := I.Left;
         Top        : constant Side := I.Top;
         Image_W    : constant Side := I.Width;
         Image_H    : constant Side := I.Height;
         Total      : constant Natural range 0 .. Max_Pixels := Image_W * Image_H;
         Colours    : constant Natural range 0 .. 256 := I.Colours;
         Palette    : constant Natural := I.Palette;
         Clear_Index : constant Natural := I.Clear_Index;
         Interlaced : constant Boolean := I.Interlaced;
         See_Through : constant Boolean := I.Transparent;

         --  Each entry is its prefix entry and one more byte.
         Prefix : Code_Links := [others => 0];
         Last   : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
         First  : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
         Length : Code_Lengths := [for I in Code => (if I < Clear_Code then 1 else 0)];

         Next_Free : Natural range 0 .. Table_Size := Clear_Code + 2;
         Width     : Natural range 2 .. 12 := Min_Size + 1;
         Old       : Integer := -1;   --  the code before, -1 after a Clear

         --  The bits, low first, across the sub-blocks.
         Pos        : Natural := I.Data_Start;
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
                        null;   --  what is under it shows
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
                     else   --  past the colour table: black
                        Image (At_Pixel) := 0;
                        Image (At_Pixel + 1) := 0;
                        Image (At_Pixel + 2) := 0;
                        Image (At_Pixel + 3) := 255;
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
   end Draw;

   procedure Decode
     (Data   : Byte_Array;
      Image  : in out Byte_Array;
      H      : out Header;
      Result : out Status)
   is
      I : Image_Layout;
   begin
      Scan (Data, H, I, Result);
      if Result /= Ok then
         return;
      end if;
      if Image'Length < Image_Size (H) then
         Result := Too_Small;
         return;
      end if;

      --  The screen is transparent until drawn on.
      for K in Image'First .. Image'First + Image_Size (H) - 1 loop
         Image (K) := 0;
      end loop;
      Draw (Data, I, H.Width, H.Height, Image, Result);
   end Decode;

   --  ---------------------------------------------------------- animation

   procedure Start
     (Data   : Byte_Array;
      H      : Header;
      A      : out Animation;
      Canvas : in out Byte_Array;
      Saved  : in out Byte_Array;
      Result : out Status)
   is
      W, Ht, Palette, Colours, Next : Natural;
   begin
      A := (Width => H.Width, Height => H.Height, others => <>);
      pragma Warnings (GNATprove, Off, "is set by ""Scan_Screen""",
                       Reason => "the screen's size is the header's, grown to hold the first image");
      Scan_Screen (Data, W, Ht, Palette, Colours, Next, Result);
      pragma Warnings (GNATprove, On, "is set by ""Scan_Screen""");
      if Result /= Ok then
         return;
      end if;
      if Canvas'Length < Image_Size (H) or else Saved'Length < Image_Size (H) then
         Result := Too_Small;
         return;
      end if;
      A.Palette := Palette;
      A.Colours := Colours;
      A.Next := Next;
      for K in Canvas'First .. Canvas'First + Image_Size (H) - 1 loop
         Canvas (K) := 0;
      end loop;
      for K in Saved'First .. Saved'First + Image_Size (H) - 1 loop
         Saved (K) := 0;
      end loop;
   end Start;

   procedure Next_Frame
     (Data   : Byte_Array;
      H      : Header;
      A      : in out Animation;
      Canvas : in out Byte_Array;
      Saved  : in out Byte_Array;
      F      : out Frame;
      Done   : out Boolean;
      Result : out Status)
   is
      Size : constant Natural := Image_Size (H);

      --  The last frame's rectangle, as far as it lies on the screen, made
      --  transparent (Clear) or put back from Saved (Restore).
      procedure Dispose (Method : Disposal_Method)
      with Pre => Canvas'Last < Natural'Last and then Saved'Last < Natural'Last
                  and then Canvas'Length >= Size and then Saved'Length >= Size
      is
         X0 : constant Natural := Natural'Min (A.Last.Left, H.Width);
         Y0 : constant Natural := Natural'Min (A.Last.Top, H.Height);
         X1 : constant Natural :=
           Natural'Min (Natural'Min (A.Last.Left, Max_Side) + Natural'Min (A.Last.Width, Max_Side), H.Width);
         Y1 : constant Natural :=
           Natural'Min (Natural'Min (A.Last.Top, Max_Side) + Natural'Min (A.Last.Height, Max_Side), H.Height);
      begin
         if Method not in Clear | Restore then
            return;
         end if;
         for Y in Y0 .. Y1 - 1 loop
            for X in X0 .. X1 - 1 loop
               declare
                  Off : constant Natural := 4 * (Y * H.Width + X);
               begin
                  for C in 0 .. 3 loop
                     Canvas (Canvas'First + Off + C) :=
                       (if Method = Clear then 0 else Saved (Saved'First + Off + C));
                  end loop;
               end;
            end loop;
         end loop;
      end Dispose;

      I          : Image_Layout;
      Ended      : Boolean;
      At_Trailer : Boolean;
      Pos        : Natural;
      Skipped    : Status;
   begin
      F := (others => <>);
      Done := False;
      if A.Ended or else A.Next < Data'First or else A.Next > Data'Last + 1
        or else not Table_Fits (A.Palette, A.Colours, Data)
      then
         A.Ended := True;
         Done := True;
         Result := Ok;
         return;
      end if;
      if Canvas'Length < Size or else Saved'Length < Size then
         Result := Too_Small;
         return;
      end if;

      Scan_Image (Data, A.Next, A.Palette, A.Colours, I, A.Loops, Ended, At_Trailer, Result);
      if Result /= Ok or else Ended then
         A.Ended := True;
         Done := Result = Ok;
         if Done and then A.Frames = 0 then   --  no image at all
            Done := False;
            Result := (if At_Trailer then Malformed else Truncated);
         end if;
         return;
      end if;

      if A.Frames > 0 then
         Dispose (A.Last.Disposal);
      end if;
      F := (Left        => I.Left,
            Top         => I.Top,
            Width       => I.Width,
            Height      => I.Height,
            Delay_Time  => I.Delay_Time,
            Disposal    => I.Disposal,
            Transparent => I.Transparent,
            Interlaced  => I.Interlaced);
      if F.Disposal = Restore then   --  the screen as it was, to be put back
         for K in 0 .. Size - 1 loop
            Saved (Saved'First + K) := Canvas (Canvas'First + K);
         end loop;
      end if;
      Draw (Data, I, H.Width, H.Height, Canvas, Result);
      A.Last := F;
      if A.Frames < Natural'Last then
         A.Frames := A.Frames + 1;
      end if;

      --  The next block, past the image's data.
      Pos := I.Data_Start;
      if Pos > Data'Last + 1 then
         A.Ended := True;
         return;
      end if;
      Skip_Sub_Blocks (Data, Pos, Skipped);
      if Result /= Ok or else Skipped /= Ok then
         A.Ended := True;
      else
         A.Next := Pos;
      end if;
   end Next_Frame;

end Pictura.GIF;
