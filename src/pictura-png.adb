with Interfaces; use Interfaces;
with Pictura.Checksums;
with Pictura.Inflate;

package body Pictura.PNG with SPARK_Mode is

   Signature : constant Byte_Array (0 .. 7) := [137, 80, 78, 71, 13, 10, 26, 10];

   function Big_Endian (Data : Byte_Array; At_Byte : Natural) return Unsigned_32 is
     (Shift_Left (Unsigned_32 (Data (At_Byte)), 24) or Shift_Left (Unsigned_32 (Data (At_Byte + 1)), 16)
      or Shift_Left (Unsigned_32 (Data (At_Byte + 2)), 8) or Unsigned_32 (Data (At_Byte + 3)))
   with Pre => At_Byte >= Data'First and then At_Byte <= Max_Input and then At_Byte + 3 <= Data'Last;

   --  Whether the four bytes at At_Byte spell Name.
   function Is_Type (Data : Byte_Array; At_Byte : Natural; Name : String) return Boolean is
     (for all K in 0 .. 3 => Data (At_Byte + K) = Byte (Character'Pos (Name (Name'First + K))))
   with Pre => Name'Length = 4 and then At_Byte >= Data'First and then At_Byte <= Max_Input
               and then At_Byte + 3 <= Data'Last;

   --  The CRC of the chunk at At_Byte (its type and data) matches.
   function CRC_Matches (Data : Byte_Array; At_Byte : Natural; Length : Natural) return Boolean is
     (Checksums.CRC_Final (Checksums.CRC_Update (Checksums.CRC_Initial, Data (At_Byte + 4 .. At_Byte + 7 + Length)))
      = Big_Endian (Data, At_Byte + 8 + Length))
   with Pre => At_Byte >= Data'First and then Data'Last <= Max_Input
               and then Length <= Max_Input and then At_Byte <= Max_Input
               and then Long_Long_Integer (At_Byte) + 11 + Long_Long_Integer (Length)
                        <= Long_Long_Integer (Data'Last);

   function Channels (C : Colour_Type) return Positive is
     (case C is
         when Grey | Indexed => 1, when Grey_Alpha => 2, when RGB => 3, when RGBA => 4)
   with Post => Channels'Result <= 4;

   function Pixel_Bits (H : Header) return Positive is (H.Depth * Channels (H.Colour))
   with Pre => Valid (H), Post => Pixel_Bits'Result <= 64;

   --  The bytes of one filtered row W pixels wide, without its filter byte.
   function Row_Bytes (H : Header; W : Natural) return Natural is ((W * Pixel_Bits (H) + 7) / 8)
   with Pre => Valid (H) and then W <= Max_Side, Post => Row_Bytes'Result <= 8 * W + 1;

   --  Adam7's seven passes, or one for a plain image.
   type Pass is record
      X0, Y0, DX, DY : Natural;
   end record;
   type Pass_Number is range 1 .. 7;
   Adam7 : constant array (Pass_Number) of Pass :=
     [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)];
   Whole : constant Pass := (0, 0, 1, 1);

   function Pass_Of (H : Header; N : Pass_Number) return Pass is
     (if H.Interlaced then Adam7 (N) else Whole)
   with Post => Pass_Of'Result.DX in 1 .. 8 and then Pass_Of'Result.DY in 1 .. 8
                and then Pass_Of'Result.X0 < 8 and then Pass_Of'Result.Y0 < 8;

   function Passes (H : Header) return Pass_Number is (if H.Interlaced then 7 else 1);

   --  The columns or rows of a pass over Size pixels from Start, every Step.
   function Extent (Size, Start, Step : Natural) return Natural is
     (if Size > Start then (Size - Start + Step - 1) / Step else 0)
   with Pre  => Step in 1 .. 8 and then Size <= Max_Side and then Start < 8,
        Post => Extent'Result <= Size;

   function Scratch_Size (H : Header) return Natural is
      Total : Long_Long_Integer := 0;
   begin
      for N in 1 .. Passes (H) loop
         pragma Loop_Invariant (Total in 0 .. Long_Long_Integer (N - 1) * (Max_Side * (8 * Max_Side + 2)));
         declare
            P    : constant Pass := Pass_Of (H, N);
            Cols : constant Natural := Extent (H.Width, P.X0, P.DX);
            Rows : constant Natural := Extent (H.Height, P.Y0, P.DY);
         begin
            if Cols > 0 then
               Total := Total + Long_Long_Integer (Rows) * Long_Long_Integer (1 + Row_Bytes (H, Cols));
            end if;
         end;
      end loop;
      --  At most 8 bytes a pixel and 2 a row in each pass, so never more.
      return (if Total in 1 .. 9 * Max_Pixels then Natural (Total) else 9 * Max_Pixels);
   end Scratch_Size;

   procedure Read_Header (Data : Byte_Array; H : out Header; Result : out Status) is
      P : constant Integer := Data'First;
   begin
      H := (others => <>);
      if Data'Length < 33 then
         Result := Truncated;
         return;
      elsif Data (P .. P + 7) /= Signature then
         Result := Malformed;
         return;
      elsif Big_Endian (Data, P + 8) /= 13 or else not Is_Type (Data, P + 12, "IHDR") then
         Result := Malformed;
         return;
      elsif not CRC_Matches (Data, P + 8, 13) then
         Result := Bad_Checksum;
         return;
      end if;
      declare
         W : constant Unsigned_32 := Big_Endian (Data, P + 16);
         T : constant Unsigned_32 := Big_Endian (Data, P + 20);
         Depth   : constant Byte := Data (P + 24);
         Colour  : constant Byte := Data (P + 25);
         Compression : constant Byte := Data (P + 26);
         Filter  : constant Byte := Data (P + 27);
         Interlace : constant Byte := Data (P + 28);
      begin
         if W = 0 or else T = 0 or else W > 2**31 - 1 or else T > 2**31 - 1
           or else Compression /= 0 or else Filter /= 0 or else Interlace > 1
           or else Colour not in 0 | 2 | 3 | 4 | 6
           or else Depth not in 1 | 2 | 4 | 8 | 16
         then
            Result := Malformed;
            return;
         elsif W > Max_Side or else T > Max_Side
           or else Long_Long_Integer (W) * Long_Long_Integer (T) > Max_Pixels
         then
            Result := Too_Large;
            return;
         end if;
         H := (Width      => Natural (W),
               Height     => Natural (T),
               Depth      => Natural (Depth),
               Colour     => (case Colour is
                                 when 0 => Grey, when 2 => RGB, when 3 => Indexed,
                                 when 4 => Grey_Alpha, when others => RGBA),
               Interlaced => Interlace = 1);
         if Valid (H) then
            Result := Ok;
         else
            H := (others => <>);
            Result := Malformed;   --  a depth this colour type cannot have
         end if;
      end;
   end Read_Header;

   ------------------------------------------------------------------------

   type Palette_Entry is record
      R, G, B, A : Byte := 0;
   end record;
   type Palette is array (Natural range 0 .. 255) of Palette_Entry;

   --  Undo the filters of every row, in place.
   procedure Unfilter (H : Header; Scratch : in out Byte_Array; Result : out Status)
   with Pre => Valid (H) and then Scratch'Last < Natural'Last and then Scratch'Length > 0
               and then Scratch'Length >= Scratch_Size (H)
   is
      Off : Natural := Scratch'First;   --  the next row's filter byte
      Bpp : constant Positive := Natural'Max (1, Pixel_Bits (H) / 8);
   begin
      for N in 1 .. Passes (H) loop
         pragma Loop_Invariant (Off >= Scratch'First and then Off <= Scratch'Last + 1);
         declare
            P    : constant Pass := Pass_Of (H, N);
            Cols : constant Natural := Extent (H.Width, P.X0, P.DX);
            Rows : constant Natural := Extent (H.Height, P.Y0, P.DY);
            Len  : constant Natural := Row_Bytes (H, Cols);
         begin
            if Cols > 0 then
               for Row in 0 .. Rows - 1 loop
                  pragma Loop_Invariant (Off >= Scratch'First and then Off <= Scratch'Last + 1);
                  if Off > Scratch'Last - Len then
                     Result := Malformed;   --  cannot be: Scratch_Size counted the rows
                     return;
                  end if;
                  declare
                     F     : constant Byte := Scratch (Off);
                     Cur   : constant Natural := Off + 1;
                     Prior : constant Integer := Cur - (Len + 1);   --  the row above, if Row > 0
                     A, B, C : Natural;
                     X     : Byte;
                  begin
                     if F > 4 then
                        Result := Malformed;
                        return;
                     end if;
                     for I in 0 .. Len - 1 loop
                        A := (if I >= Bpp then Natural (Scratch (Cur + I - Bpp)) else 0);
                        B := (if Row > 0 and then Prior >= Scratch'First then Natural (Scratch (Prior + I)) else 0);
                        C := (if Row > 0 and then I >= Bpp and then Prior >= Scratch'First
                              then Natural (Scratch (Prior + I - Bpp)) else 0);
                        X := Scratch (Cur + I);
                        case F is
                           when 0 => null;
                           when 1 => X := X + Byte (A);
                           when 2 => X := X + Byte (B);
                           when 3 => X := X + Byte ((A + B) / 2);
                           when others =>
                              declare
                                 Pa : constant Natural := abs (B - C);
                                 Pb : constant Natural := abs (A - C);
                                 Pc : constant Natural := abs (A + B - 2 * C);
                              begin
                                 if Pa <= Pb and then Pa <= Pc then
                                    X := X + Byte (A);
                                 elsif Pb <= Pc then
                                    X := X + Byte (B);
                                 else
                                    X := X + Byte (C);
                                 end if;
                              end;
                        end case;
                        Scratch (Cur + I) := X;
                     end loop;
                     Off := Cur + Len;
                  end;
               end loop;
            end if;
         end;
      end loop;
      Result := Ok;
   end Unfilter;

   --  How far past a row's first byte the last byte of sample Index is.
   function Sample_End (H : Header; Index : Natural) return Natural is
     (case H.Depth is
         when 16 => 2 * Index + 1,
         when 8  => Index,
         when others => Index * H.Depth / 8)
   with Pre => Valid (H) and then Index <= 4 * Max_Side;

   --  Sample Index of the row whose bytes start at Row, at H.Depth bits.
   function Sample (H : Header; Scratch : Byte_Array; Row, Index : Natural) return Natural is
     (case H.Depth is
         when 16 => Natural (Scratch (Row + 2 * Index)) * 256 + Natural (Scratch (Row + 2 * Index + 1)),
         when 8  => Natural (Scratch (Row + Index)),
         when others =>
            Natural (Scratch (Row + Index * H.Depth / 8)) / 2**(8 - H.Depth - Index * H.Depth mod 8)
              mod 2**H.Depth)
   with Pre => Valid (H) and then Index <= 4 * Max_Side and then Row >= Scratch'First
               and then Long_Long_Integer (Row) + Long_Long_Integer (Sample_End (H, Index))
                        <= Long_Long_Integer (Scratch'Last);

   --  A sample at H.Depth as 8 bits.
   function To_8 (H : Header; V : Natural) return Byte is
     (case H.Depth is
         when 16 => Byte (V / 256 mod 256),
         when 8  => Byte (V mod 256),
         when 4  => Byte (V mod 16 * 17),
         when 2  => Byte (V mod 4 * 85),
         when others => Byte (V mod 2 * 255))
   with Pre => Valid (H);

   procedure Write_Pixels
     (H       : Header;
      Scratch : Byte_Array;
      Colours : Palette;
      Entries : Natural;
      Has_Key : Boolean;
      Key_16  : Natural;
      Key_G16, Key_B16 : Natural;
      Image   : in out Byte_Array;
      Result  : out Status)
   with Pre => Valid (H) and then Image'Last < Natural'Last
               and then Image'Length >= Image_Size (H)
               and then Scratch'Last < Natural'Last and then Scratch'Length > 0
   is
      Off : Natural := Scratch'First;
      Ch  : constant Positive := Channels (H.Colour);
   begin
      for N in 1 .. Passes (H) loop
         pragma Loop_Invariant (Off >= Scratch'First and then Off <= Scratch'Last + 1);
         declare
            P    : constant Pass := Pass_Of (H, N);
            Cols : constant Natural := Extent (H.Width, P.X0, P.DX);
            Rows : constant Natural := Extent (H.Height, P.Y0, P.DY);
            Len  : constant Natural := Row_Bytes (H, Cols);
         begin
            if Cols > 0 then
               for Row in 0 .. Rows - 1 loop
                  pragma Loop_Invariant (Off >= Scratch'First and then Off <= Scratch'Last + 1);
                  if Off > Scratch'Last - Len then
                     Result := Malformed;
                     return;
                  end if;
                  for Col in 0 .. Cols - 1 loop
                     declare
                        X : constant Natural := P.X0 + Col * P.DX;
                        Y : constant Natural := P.Y0 + Row * P.DY;
                        Row_Start : constant Natural := Off + 1;
                        First_Sample : constant Natural := Col * Ch;
                        V : array (1 .. 4) of Natural := [others => 0];
                        R, G, B, A : Byte;
                     begin
                        --  Never false: a pass's columns and rows are inside the image,
                        --  and a row's samples inside its bytes.
                        if X >= H.Width or else Y >= H.Height
                          or else Sample_End (H, First_Sample + Ch - 1) >= Len
                        then
                           Result := Malformed;
                           return;
                        end if;
                        for K in 1 .. Ch loop
                           V (K) := Sample (H, Scratch, Row_Start, First_Sample + K - 1);
                        end loop;
                        case H.Colour is
                           when Grey =>
                              R := To_8 (H, V (1));
                              G := R;
                              B := R;
                              A := (if Has_Key and then V (1) = Key_16 then 0 else 255);
                           when Grey_Alpha =>
                              R := To_8 (H, V (1));
                              G := R;
                              B := R;
                              A := To_8 (H, V (2));
                           when RGB =>
                              R := To_8 (H, V (1));
                              G := To_8 (H, V (2));
                              B := To_8 (H, V (3));
                              A := (if Has_Key and then V (1) = Key_16 and then V (2) = Key_G16
                                    and then V (3) = Key_B16 then 0 else 255);
                           when RGBA =>
                              R := To_8 (H, V (1));
                              G := To_8 (H, V (2));
                              B := To_8 (H, V (3));
                              A := To_8 (H, V (4));
                           when Indexed =>
                              if V (1) >= Entries or else V (1) > 255 then
                                 Result := Malformed;   --  past the palette
                                 return;
                              end if;
                              R := Colours (V (1)).R;
                              G := Colours (V (1)).G;
                              B := Colours (V (1)).B;
                              A := Colours (V (1)).A;
                        end case;
                        declare
                           At_Pixel : constant Long_Long_Integer :=
                             Long_Long_Integer (Image'First)
                             + 4 * (Long_Long_Integer (Y) * Long_Long_Integer (H.Width) + Long_Long_Integer (X));
                        begin
                           if At_Pixel + 3 > Long_Long_Integer (Image'Last) then
                              Result := Malformed;   --  cannot be: X and Y are inside the image
                              return;
                           end if;
                           Image (Natural (At_Pixel)) := R;
                           Image (Natural (At_Pixel) + 1) := G;
                           Image (Natural (At_Pixel) + 2) := B;
                           Image (Natural (At_Pixel) + 3) := A;
                        end;
                     end;
                  end loop;
                  Off := Off + 1 + Len;
               end loop;
            end if;
         end;
      end loop;
      Result := Ok;
   end Write_Pixels;

   procedure Decode
     (Data    : Byte_Array;
      Scratch : in out Byte_Array;
      Image   : in out Byte_Array;
      H       : out Header;
      Result  : out Status)
   is
      Pos        : Natural;
      Colours    : Palette := [others => (A => 255, others => 0)];
      Entries    : Natural := 0;
      Has_Key    : Boolean := False;
      Key_16, Key_G16, Key_B16 : Natural := 0;
      Seen_PLTE, Seen_tRNS, Seen_IEND : Boolean := False;
      IDAT_First : Integer := -1;   --  where the first IDAT's data starts
      IDAT_Last  : Integer := -1;
      IDAT_Done  : Boolean := False;   --  a chunk has come after the IDATs
   begin
      Read_Header (Data, H, Result);
      if Result /= Ok then
         return;
      elsif Scratch'Length < Scratch_Size (H) or else Image'Length < Image_Size (H)
        or else Scratch'Length = 0 or else Image'Length = 0
      then
         Result := Too_Small;
         return;
      end if;

      --  Every chunk, from the one after IHDR: CRCs, order, PLTE and tRNS.
      Pos := Data'First + 33;
      while not Seen_IEND loop
         pragma Loop_Invariant (Pos >= Data'First and then Pos <= Data'Last + 1 and then Valid (H));
         pragma Loop_Invariant (Entries <= 256);
         pragma Loop_Invariant (Scratch'Length >= Scratch_Size (H) and then Image'Length >= Image_Size (H)
                                and then Scratch'Length > 0 and then Image'Length > 0);
         pragma Loop_Invariant (IDAT_First < 0 or else
                                (IDAT_First >= Data'First and then IDAT_Last <= Data'Last
                                 and then IDAT_First <= IDAT_Last + 1));
         pragma Loop_Variant (Increases => Pos);
         if Pos + 11 > Data'Last then
            Result := Truncated;
            return;
         end if;
         declare
            Len : constant Unsigned_32 := Big_Endian (Data, Pos);
            T   : constant Natural := Pos + 4;
            D   : constant Natural := Pos + 8;
         begin
            if Len > 2**31 - 1 then
               Result := Malformed;
               return;
            elsif Len > Unsigned_32 (Data'Last - Pos - 11) then
               Result := Truncated;
               return;
            elsif not CRC_Matches (Data, Pos, Natural (Len)) then
               Result := Bad_Checksum;
               return;
            end if;

            if Is_Type (Data, T, "IDAT") then
               if IDAT_Done then
                  Result := Malformed;   --  IDATs must follow each other
                  return;
               elsif IDAT_First < 0 then
                  IDAT_First := D;
                  IDAT_Last := D + Natural (Len) - 1;
               end if;
            else
               if IDAT_First >= 0 then
                  IDAT_Done := True;
               end if;
               if Is_Type (Data, T, "IEND") then
                  Seen_IEND := True;
               elsif Is_Type (Data, T, "IHDR") then
                  Result := Malformed;
                  return;
               elsif Is_Type (Data, T, "PLTE") then
                  if Seen_PLTE or else IDAT_First >= 0 or else Seen_tRNS
                    or else H.Colour in Grey | Grey_Alpha
                    or else Len mod 3 /= 0 or else Len = 0 or else Len > 768
                  then
                     Result := Malformed;
                     return;
                  end if;
                  Seen_PLTE := True;
                  Entries := Natural (Len) / 3;
                  for K in 0 .. Entries - 1 loop
                     Colours (K) := (R => Data (D + 3 * K), G => Data (D + 3 * K + 1),
                                     B => Data (D + 3 * K + 2), A => 255);
                  end loop;
               elsif Is_Type (Data, T, "tRNS") then
                  if Seen_tRNS or else IDAT_First >= 0 then
                     Result := Malformed;
                     return;
                  end if;
                  Seen_tRNS := True;
                  case H.Colour is
                     when Indexed =>
                        if not Seen_PLTE or else Natural (Len) > Entries then
                           Result := Malformed;
                           return;
                        end if;
                        for K in 0 .. Natural (Len) - 1 loop
                           Colours (K).A := Data (D + K);
                        end loop;
                     when Grey =>
                        if Len /= 2 then
                           Result := Malformed;
                           return;
                        end if;
                        Has_Key := True;
                        Key_16 := Natural (Data (D)) * 256 + Natural (Data (D + 1));
                     when RGB =>
                        if Len /= 6 then
                           Result := Malformed;
                           return;
                        end if;
                        Has_Key := True;
                        Key_16 := Natural (Data (D)) * 256 + Natural (Data (D + 1));
                        Key_G16 := Natural (Data (D + 2)) * 256 + Natural (Data (D + 3));
                        Key_B16 := Natural (Data (D + 4)) * 256 + Natural (Data (D + 5));
                     when Grey_Alpha | RGBA =>
                        Result := Malformed;   --  these have alpha already
                        return;
                  end case;
               elsif Data (T) / 32 mod 2 = 0 then
                  Result := Unsupported;   --  a critical chunk Pictura does not know
                  return;
               end if;
            end if;
            Pos := D + Natural (Len) + 4;
         end;
      end loop;

      if IDAT_First < 0 or else (H.Colour = Indexed and then not Seen_PLTE) then
         Result := Malformed;
         return;
      end if;

      declare
         Need     : constant Natural := Scratch_Size (H);
         Produced : Natural;
         Inflated : Status;
      begin
         Inflate.Decompress (Data, IDAT_First, IDAT_Last, Inflate.IDAT_Chunks,
                             Scratch (Scratch'First .. Scratch'First + Need - 1), Produced, Inflated);
         if Inflated = Too_Small or else (Inflated = Ok and then Produced /= Need) then
            Result := Malformed;   --  more or less image data than the header says
            return;
         elsif Inflated /= Ok then
            Result := Inflated;
            return;
         end if;
      end;

      Unfilter (H, Scratch, Result);
      if Result = Ok then
         Write_Pixels (H, Scratch, Colours, Entries, Has_Key, Key_16, Key_G16, Key_B16,
                       Image, Result);
      end if;
   end Decode;

end Pictura.PNG;
