with Interfaces;
with Pictura.Fax;
with Pictura.Inflate;
with Pictura.Lab;
with Pictura.LZW;

package body Pictura.TIFF with SPARK_Mode is

   subtype Wide is Long_Long_Integer;

   ------------------------------------------------------------------------
   --  Numbers in the file
   ------------------------------------------------------------------------

   --  N bytes (at most 8) at Offset, as a number in the file's byte order.
   procedure Read_Number
     (S : in out Source; Offset : Wide; N : Natural; Little : Boolean; V : out Wide; Ok : out Boolean)
   with Pre => N in 1 .. 8, Post => (if Ok then V >= 0)
   is
      B   : Byte_Array (0 .. N - 1);
      Got : Natural;
   begin
      V := 0;
      Ok := False;
      if Offset < 0 or else Offset > 2**62 then
         return;
      end if;
      Read_At (S, Offset, B, Got);
      if Got /= N then
         return;
      end if;
      for K in 0 .. N - 1 loop
         pragma Loop_Invariant (V >= 0);
         declare
            Next : constant Byte := (if Little then B (N - 1 - K) else B (K));
         begin
            if V >= 2**55 then
               return;   --  past 2**63: no file is that large
            end if;
            V := V * 256 + Wide (Next);
         end;
      end loop;
      Ok := True;
   end Read_Number;

   --  Tag types: the bytes of one value, 0 for a type not read here.
   function Type_Size (T : Wide) return Natural is
     (case T is
         when 1 | 7 => 1,      --  BYTE, UNDEFINED
         when 3 => 2,          --  SHORT
         when 4 | 13 => 4,     --  LONG, IFD
         when 5 | 16 | 18 => 8,   --  RATIONAL, LONG8, IFD8
         when others => 0);

   --  2**Bits for a sample's depth: a table the prover reads more easily.
   function Levels (Bits : Natural) return Positive is
     (case Bits is when 1 => 2, when 2 => 4, when 4 => 16, when 8 => 256, when others => 65_536);

   type Tag_Entry is record
      Present   : Boolean := False;
      Size      : Natural := 0;          --  of one value
      Count     : Wide := 0;
      Values_At : File_Offset := 0;
      Rational  : Boolean := False;     --  of type RATIONAL: two LONGs, N / D
   end record;

   type Tag_Name is
     (Width, Height, Bits, Compression, Photometric, Fill_Order, Strip_Offsets, Orientation, Samples,
      Rows_Per_Strip, Strip_Counts, Planar, Predictor, Colour_Map, Tile_Width, Tile_Height, Tile_Offsets,
      Tile_Counts, Ink_Set, Extra_Samples, Sample_Format, White_Point, Luma, Subsampling, Reference,
      T4_Options, JPEG_Tables);

   Tag_Number : constant array (Tag_Name) of Wide :=
     [Width => 256, Height => 257, Bits => 258, Compression => 259, Photometric => 262, Fill_Order => 266,
      Strip_Offsets => 273, Orientation => 274, Samples => 277, Rows_Per_Strip => 278, Strip_Counts => 279,
      Planar => 284, Predictor => 317, Colour_Map => 320, Tile_Width => 322, Tile_Height => 323,
      Tile_Offsets => 324, Tile_Counts => 325, Ink_Set => 332, Extra_Samples => 338, Sample_Format => 339,
      White_Point => 318, Luma => 529, Subsampling => 530, Reference => 532, T4_Options => 292,
      JPEG_Tables => 347];

   --  The tags whose values are RATIONAL, and only they.
   function Is_Rational (T : Tag_Name) return Boolean is (T in White_Point | Luma | Reference);

   type Tag_Set is array (Tag_Name) of Tag_Entry;

   --  Value I of a tag, or Default when it is absent.
   procedure Value
     (S : in out Source; T : Tag_Entry; I : Wide; Little : Boolean; Default : Wide;
      V : out Wide; Ok : out Boolean)
   with Pre => I >= 0
   is
   begin
      if not T.Present then
         V := Default;
         Ok := True;
      elsif I >= T.Count or else T.Size not in 1 .. 8 or else I > 2**40 then
         V := 0;
         Ok := False;
      else
         Read_Number (S, T.Values_At + I * Wide (T.Size), T.Size, Little, V, Ok);
      end if;
   end Value;

   --  Value I of a RATIONAL tag as libtiff gives it: (float) N / (float) D,
   --  0 when D is 0; Default when the tag is absent.
   procedure Rational_Value
     (S : in out Source; T : Tag_Entry; I : Wide; Little : Boolean; Default : Rational;
      V : out Rational; Ok : out Boolean)
   with Pre => I >= 0
   is
      N, D : Wide := 0;
   begin
      V := Default;
      if not T.Present then
         Ok := True;
         return;
      elsif I >= T.Count or else not T.Rational or else I > 2**40 then
         Ok := False;
         return;
      end if;
      Read_Number (S, T.Values_At + I * 8, 4, Little, N, Ok);
      if Ok then
         Read_Number (S, T.Values_At + I * 8 + 4, 4, Little, D, Ok);
      end if;
      if not Ok or else N > 2**32 - 1 or else D > 2**32 - 1 then
         Ok := False;
      elsif D = 0 then
         V := 0.0;
      else
         pragma Assert (N in 0 .. 2**32 - 1 and then D in 1 .. 2**32 - 1);
         pragma Assert (Float (D) >= 1.0 and then Float (N) <= 4.3E9);
         V := Float'Min (4.3E9, Float (N) / Float (D));   --  cannot pass: N is at most 2**32 - 1
      end if;
   end Rational_Value;

   ------------------------------------------------------------------------
   --  Pages
   ------------------------------------------------------------------------

   type File_Header is record
      Little : Boolean := True;
      Big    : Boolean := False;   --  BigTIFF
      First  : Wide := 0;          --  the first IFD
   end record;

   procedure Read_File_Header (S : in out Source; F : out File_Header; Result : out Status) is
      B   : Byte_Array (0 .. 3);
      Got : Natural;
      V   : Wide;
      Ok  : Boolean;
   begin
      F := (others => <>);
      Read_At (S, 0, B, Got);
      if Got < 4 then
         Result := Truncated;
         return;
      elsif B (0) = 73 and then B (1) = 73 then
         F.Little := True;
      elsif B (0) = 77 and then B (1) = 77 then
         F.Little := False;
      else
         Result := Malformed;
         return;
      end if;
      Read_Number (S, 2, 2, F.Little, V, Ok);
      if not Ok or else V not in 42 | 43 then
         Result := Malformed;
         return;
      end if;
      F.Big := V = 43;
      if F.Big then
         Read_Number (S, 4, 2, F.Little, V, Ok);
         if not Ok or else V /= 8 then
            Result := Malformed;
            return;
         end if;
         Read_Number (S, 8, 8, F.Little, F.First, Ok);
      else
         Read_Number (S, 4, 4, F.Little, F.First, Ok);
      end if;
      Result := (if Ok then Pictura.Ok else Truncated);
   end Read_File_Header;

   --  The offset of page Number's IFD.
   procedure Find_IFD
     (S : in out Source; F : File_Header; Number : Natural; At_IFD : out Wide; Result : out Status)
   is
      Off   : Wide := F.First;
      Count : Wide;
      Ok    : Boolean;
      Count_Size : constant Natural := (if F.Big then 8 else 2);
      Entry_Size : constant Natural := (if F.Big then 20 else 12);
   begin
      At_IFD := 0;
      if Number >= Max_Pages then
         Result := Too_Large;
         return;
      end if;
      for K in 0 .. Number loop
         if Off <= 0 or else Off > 2**62 then
            Result := Malformed;   --  no such page
            return;
         elsif K = Number then
            At_IFD := Off;
            Result := Pictura.Ok;
            return;
         end if;
         Read_Number (S, Off, Count_Size, F.Little, Count, Ok);
         if not Ok or else Count > 65_535 then
            Result := (if Ok then Malformed else Truncated);
            return;
         end if;
         Read_Number (S, Off + Wide (Count_Size) + Count * Wide (Entry_Size), (if F.Big then 8 else 4),
                      F.Little, Off, Ok);
         if not Ok then
            Result := Truncated;
            return;
         end if;
      end loop;
      Result := Malformed;
   end Find_IFD;

   procedure Count_Pages (S : in out Source; Count : out Natural; Result : out Status) is
      F   : File_Header;
      Off : Wide;
      N   : Wide;
      Ok  : Boolean;
   begin
      Count := 0;
      Read_File_Header (S, F, Result);
      if Result /= Pictura.Ok then
         return;
      end if;
      Off := F.First;
      while Off > 0 and then Off <= 2**62 and then Count < Max_Pages loop
         Count := Count + 1;
         Read_Number (S, Off, (if F.Big then 8 else 2), F.Little, N, Ok);
         if not Ok or else N > 65_535 then
            Result := (if Ok then Malformed else Truncated);
            return;
         end if;
         Read_Number (S, Off + (if F.Big then 8 else 2) + N * (if F.Big then 20 else 12), (if F.Big then 8 else 4),
                      F.Little, Off, Ok);
         if not Ok then
            Result := Truncated;
            return;
         end if;
      end loop;
      Result := Pictura.Ok;
   end Count_Pages;

   procedure Read_Page (S : in out Source; Number : Natural; P : out Page; Result : out Status) is
      F     : File_Header;
      IFD   : Wide;
      Count : Wide;
      Tags  : Tag_Set;
      Ok    : Boolean;
      V     : Wide;

      --  Tag T's first value, or Default; All_Read becomes False when it cannot be read.
      All_Read : Boolean := True;
      procedure Get (T : Tag_Name; Default : Wide; Into : out Wide) is
         Good : Boolean;
      begin
         Value (S, Tags (T), 0, F.Little, Default, Into, Good);
         All_Read := All_Read and then Good;
      end Get;

      Width_V, Height_V, Bits_V, Comp_V, Photo_V, Fill_V, Orient_V, Samples_V, Rows_V, Planar_V,
      Pred_V, Tile_W_V, Tile_H_V, Extra_V, Format_V, Ink_V, T4_V : Wide := 0;

      --  The directory's entries, Count of them at IFD: each tag this reader
      --  uses, with where its values are (in the entry itself when they fit).
      procedure Read_Entries is

      begin
         for K in 0 .. Count - 1 loop
            declare
               E      : constant Wide := IFD + (if F.Big then 8 else 2) + K * (if F.Big then 20 else 12);
               Tag, Typ, N, Off : Wide := 0;
               Field  : constant Wide := E + (if F.Big then 12 else 8);   --  the value field
            begin
               Read_Number (S, E, 2, F.Little, Tag, Ok);
               if Ok then
                  Read_Number (S, E + 2, 2, F.Little, Typ, Ok);
               end if;
               if Ok then
                  Read_Number (S, E + 4, (if F.Big then 8 else 4), F.Little, N, Ok);
               end if;
               if not Ok then
                  Result := Truncated;
                  return;
               end if;
               for T in Tag_Name loop
                  if Tag_Number (T) = Tag and then not Tags (T).Present then
                     if Type_Size (Typ) = 0 or else N < 1 or else N > 2**31 or else Is_Rational (T) /= (Typ = 5) then
                        Result := Malformed;
                        return;
                     end if;
                     if N * Wide (Type_Size (Typ)) <= (if F.Big then 8 else 4) then
                        Off := Field;
                     else
                        Read_Number (S, Field, (if F.Big then 8 else 4), F.Little, Off, Ok);
                        if not Ok then
                           Result := Truncated;
                           return;
                        end if;
                     end if;
                     if Off not in 0 .. 2**62 then
                        Result := Truncated;
                        return;
                     end if;
                     Tags (T) := (Present => True, Size => Type_Size (Typ), Count => N, Values_At => Off,
                                  Rational => Typ = 5);
                  end if;
               end loop;
            end;
         end loop;
         Result := Pictura.Ok;
      end Read_Entries;

      --  The tags' values, each with its default when absent, checked: a
      --  size within bounds, and the same depth for every sample.
      procedure Read_Values is

      begin
         Get (Width, 0, Width_V);
         Get (Height, 0, Height_V);
         Get (Bits, 1, Bits_V);
         Get (Compression, 1, Comp_V);
         Get (Photometric, -1, Photo_V);
         Get (Fill_Order, 1, Fill_V);
         Get (Orientation, 1, Orient_V);
         Get (Samples, 1, Samples_V);
         Get (Rows_Per_Strip, 2**32 - 1, Rows_V);
         Get (Planar, 1, Planar_V);
         Get (Predictor, 1, Pred_V);
         Get (T4_Options, 0, T4_V);
         Get (Tile_Width, 0, Tile_W_V);
         Get (Tile_Height, 0, Tile_H_V);
         Get (Extra_Samples, 0, Extra_V);
         Get (Sample_Format, 1, Format_V);
         Get (Ink_Set, 1, Ink_V);
         if not All_Read then
            Result := Truncated;
            return;
         end if;

         if Width_V <= 0 or else Height_V <= 0 or else Photo_V < 0 then
            Result := Malformed;
            return;
         elsif Width_V > Max_Side or else Height_V > Max_Side then
            Result := Too_Large;
            return;
         elsif Format_V not in 1 .. 4 then
            Result := (if Format_V in 5 | 6 then Unsupported else Malformed);   --  complex samples
            return;
         elsif Samples_V not in 1 .. 8
           or else (Format_V = 3 and then Bits_V not in 16 | 24 | 32 | 64)
           or else (Format_V /= 3 and then Bits_V not in 1 | 2 | 4 | 8 | 16 | 32 | 64)
         then
            Result := (if Samples_V in 1 .. 8 and then Bits_V in 1 .. 64 then Unsupported else Malformed);
            return;
         end if;

         --  Every sample has the same depth and format.
         for K in 1 .. Samples_V - 1 loop
            if Tags (Bits).Present and then Tags (Bits).Count > K then
               Value (S, Tags (Bits), K, F.Little, 1, V, Ok);
               if not Ok then
                  Result := Truncated;
                  return;
               elsif V /= Bits_V then
                  Result := Unsupported;
                  return;
               end if;
            end if;
            if Tags (Sample_Format).Present and then Tags (Sample_Format).Count > K then
               Value (S, Tags (Sample_Format), K, F.Little, 1, V, Ok);
               if not Ok then
                  Result := Truncated;
                  return;
               elsif V /= Format_V then
                  Result := Unsupported;
                  return;
               end if;
            end if;
         end loop;
         Result := Pictura.Ok;
      end Read_Values;

      --  The page's shape and order into P, then its compression and
      --  predictor (only those read here).
      procedure Read_Coding is

      begin
         P.Width := Natural (Width_V);
         P.Height := Natural (Height_V);
         P.Bits := Natural (Bits_V);
         P.Samples := Natural (Samples_V);
         P.Little_Endian := F.Little;
         P.Orientation := (if Orient_V in 1 .. 8 then Natural (Orient_V) else 1);
         P.Fill_Reversed := Fill_V = 2;
         P.Planar := Planar_V = 2 and then Samples_V > 1;
         P.Format := (case Format_V is when 2 => Signed_Integer, when 3 => Floating_Point,
                      when others => Unsigned_Integer);   --  4 is "undefined": read as unsigned

         case Comp_V is
            when 1 => P.Compression := None;
            when 5 => P.Compression := LZW;
            when 8 | 32_946 => P.Compression := Deflate;
            when 32_773 => P.Compression := PackBits;
            when 2 => P.Compression := Fax_RLE;
            when 3 => P.Compression := Fax_G3;
            when 4 => P.Compression := Fax_G4;
            when 7 => P.Compression := JPEG;
            when others =>
               Result := Unsupported;   --  old-style JPEG (6), zstd and the rest
               return;
         end case;
         --  Fax holds one bilevel sample a pixel.
         if P.Compression in Fax_RLE | Fax_G3 | Fax_G4 and then (Bits_V /= 1 or else Samples_V /= 1) then
            Result := Unsupported;
            return;
         end if;
         P.Fax_2D := P.Compression = Fax_G3 and then T4_V mod 2 = 1;

         --  As libtiff: a predictor only with these compressions.
         if Pred_V = 2 then
            if P.Bits not in 8 | 16 | 32 | 64 then
               Result := Malformed;
               return;
            end if;
            P.Predictor := (if P.Compression in LZW | Deflate then Horizontal else No_Predictor);
         elsif Pred_V = 3 then
            if P.Format /= Floating_Point then
               Result := Malformed;
               return;
            end if;
            P.Predictor := (if P.Compression in LZW | Deflate then Floating else No_Predictor);
         elsif Pred_V /= 1 then
            Result := Unsupported;
            return;
         end if;
         Result := Pictura.Ok;
      end Read_Coding;

      --  YCbCr and L*a*b*: what libtiff's RGBA reader takes (three samples,
      --  of 8 bits for YCbCr, 8 or 16 for L*a*b*, which it reads only
      --  contiguous), and the tags their conversion needs.
      procedure Read_Colour is
         Good : Boolean;
         Sub  : array (0 .. 1) of Wide := [2, 2];
      begin
         if P.Samples /= 3 or else P.Format = Floating_Point
           or else (P.Photometric = YCbCr and then P.Bits /= 8)
           or else (P.Photometric /= YCbCr and then (P.Bits not in 8 | 16 or else P.Planar))
         then
            Result := Unsupported;
            return;
         end if;
         if P.Photometric /= YCbCr then
            P.Format := Unsigned_Integer;   --  as libtiff: a* and b* are read as the encoding says, whatever the tag
            for I in 0 .. 1 loop
               Rational_Value (S, Tags (White_Point), Wide (I), F.Little, P.White_Point (I), P.White_Point (I),
                               Good);
               if not Good then
                  Result := Malformed;
                  return;
               end if;
            end loop;
            if P.White_Point (0) not in 0.001 .. 1.0 or else P.White_Point (1) not in 0.001 .. 1.0 then
               Result := Unsupported;   --  a chromaticity no white has
               return;
            end if;
            Result := Pictura.Ok;
            return;
         end if;

         for I in 0 .. 1 loop
            if Tags (Subsampling).Present then
               Value (S, Tags (Subsampling), Wide (I), F.Little, 2, Sub (I), Good);
               if not Good then
                  Result := Malformed;
                  return;
               end if;
            end if;
         end loop;
         if Sub (0) not in 1 | 2 | 4 or else Sub (1) not in 1 | 2 | 4 then
            Result := Malformed;
            return;
         elsif Sub (1) > Sub (0) and then not (Sub (0) = 1 and then Sub (1) = 2) then
            Result := Unsupported;   --  more down than across: libtiff reads only 1 by 2
            return;
         elsif Width_V < Sub (0) or else Height_V < Sub (1) then
            Result := Malformed;     --  smaller than one unit, which libtiff refuses
            return;
         end if;
         P.Sub_Across := Positive (Sub (0));
         P.Sub_Down := Positive (Sub (1));
         if Subsampled (P) and then (P.Planar or else P.Predictor /= No_Predictor) then
            Result := Unsupported;
            return;
         end if;
         for I in 0 .. 2 loop
            Rational_Value (S, Tags (Luma), Wide (I), F.Little, P.Luma (I), P.Luma (I), Good);
            if not Good then
               Result := Malformed;
               return;
            end if;
         end loop;
         for I in 0 .. 5 loop
            Rational_Value (S, Tags (Reference), Wide (I), F.Little, P.Reference (I), P.Reference (I), Good);
            if not Good or else P.Reference (I) >= 2_147_483_648.0 then
               Result := Malformed;
               return;
            end if;
            pragma Loop_Invariant (for all J in 0 .. I => P.Reference (J) < 2_147_483_648.0);
         end loop;
         if P.Luma (1) < 1.0E-10 then
            Result := Malformed;   --  0: libtiff divides by it
            return;
         end if;
         Result := Pictura.Ok;
      end Read_Colour;

      --  What the samples are: their photometric meaning, any alpha, and the
      --  colour map of a palette page.
      procedure Read_Samples is
            Base : Natural;
      begin
            case Photo_V is
               when 0 => P.Photometric := White_Is_Zero;
               when 1 => P.Photometric := Black_Is_Zero;
               when 2 => P.Photometric := RGB;
               when 3 => P.Photometric := Palette;
               when 5 =>
                  if Ink_V /= 1 then
                     Result := Unsupported;   --  inks other than cyan, magenta, yellow and black
                     return;
                  end if;
                  P.Photometric := CMYK;
               when 6 => P.Photometric := YCbCr;
               when 8 => P.Photometric := CIELab;
               when 9 => P.Photometric := ICCLab;
               when others =>
                  Result := Unsupported;   --  ITU L*a*b*, masks, LogLuv and the rest
                  return;
            end case;
            if P.Photometric in YCbCr | CIELab | ICCLab then
               Read_Colour;
               if Result /= Pictura.Ok then
                  return;
               end if;
            end if;
            Base := (case P.Photometric is when RGB | YCbCr | CIELab | ICCLab => 3, when CMYK => 4, when others => 1);
            if P.Samples < Base
              or else (P.Photometric in RGB | CMYK and then P.Bits < 8)
              or else (P.Photometric = Palette
                       and then (P.Bits > 8 or else P.Samples /= 1 or else P.Format /= Unsigned_Integer))
            then
               Result := (if P.Samples < Base then Malformed else Unsupported);
               return;
            end if;
            if P.Samples > Base then
               P.Alpha := (case Extra_V is
                              when 1 => Associated, when 2 => Unassociated, when others => No_Alpha);
               if P.Photometric = CMYK and then P.Alpha = Associated then
                  Result := Unsupported;   --  premultiplied ink
                  return;
               end if;
            end if;
            if P.Photometric = Palette then
               if not Tags (Colour_Map).Present or else Tags (Colour_Map).Size /= 2
                 or else Tags (Colour_Map).Count /= 3 * Wide (Levels (P.Bits))
               then
                  Result := Malformed;
                  return;
               end if;
               P.Colour_Map_At := Tags (Colour_Map).Values_At;
            end if;
         Result := Pictura.Ok;
      end Read_Samples;

      --  Strips or tiles: their size, how many there are across and down,
      --  and where their offsets and byte counts are.
      procedure Read_Blocks is
            Offs, Counts : Tag_Entry;
            Planes : constant Natural := (if P.Planar then P.Samples else 1);
      begin
            if Tags (Tile_Width).Present or else Tags (Tile_Offsets).Present then
               if Tile_W_V not in 1 .. Max_Side or else Tile_H_V not in 1 .. Max_Side then
                  Result := Malformed;
                  return;
               end if;
               P.Block_Width := Natural (Tile_W_V);
               P.Block_Height := Natural (Tile_H_V);
               Offs := Tags (Tile_Offsets);
               Counts := Tags (Tile_Counts);
            else
               P.Block_Width := P.Width;
               P.Block_Height := (if Rows_V in 1 .. Height_V then Natural (Rows_V) else P.Height);
               Offs := Tags (Strip_Offsets);
               Counts := Tags (Strip_Counts);
            end if;
            if Subsampled (P) and then P.Block_Height mod P.Sub_Down /= 0 and then P.Block_Height < P.Height then
               Result := Malformed;   --  a strip that cuts units in two
               return;
            end if;
            declare
               Across : constant Wide := (Width_V + Wide (P.Block_Width) - 1) / Wide (P.Block_Width);
               Down   : constant Wide := (Height_V + Wide (P.Block_Height) - 1) / Wide (P.Block_Height);
            begin
               if Across not in 1 .. Max_Side or else Down not in 1 .. Max_Side then
                  Result := Malformed;   --  cannot be: a block is at least one pixel
                  return;
               end if;
               P.Blocks_Across := Natural (Across);
               P.Blocks_Down := Natural (Down);
            end;
            if not Offs.Present or else not Counts.Present
              or else Offs.Size not in 2 | 4 | 8 or else Counts.Size not in 2 | 4 | 8
              or else Offs.Count < Wide (P.Blocks_Across) * Wide (P.Blocks_Down) * Wide (Planes)
              or else Counts.Count < Offs.Count
            then
               Result := Malformed;
               return;
            end if;
            P.Offsets_At := Offs.Values_At;
            P.Offsets_Size := Offs.Size;
            P.Counts_At := Counts.Values_At;
            P.Counts_Size := Counts.Size;
         Result := Pictura.Ok;
      end Read_Blocks;
   begin
      P := (others => <>);
      Read_File_Header (S, F, Result);
      if Result /= Pictura.Ok then
         return;
      end if;
      Find_IFD (S, F, Number, IFD, Result);
      if Result /= Pictura.Ok then
         return;
      end if;
      Read_Number (S, IFD, (if F.Big then 8 else 2), F.Little, Count, Ok);
      if not Ok then
         Result := Truncated;
         return;
      elsif Count > 65_535 then
         Result := Malformed;
         return;
      end if;

      Read_Entries;
      if Result /= Pictura.Ok then
         return;
      end if;

      Read_Values;
      if Result /= Pictura.Ok then
         return;
      end if;

      Read_Coding;
      if Result /= Pictura.Ok then
         return;
      end if;

      Read_Samples;
      if Result /= Pictura.Ok then
         return;
      end if;

      Read_Blocks;
      if Result /= Pictura.Ok then
         return;
      end if;

      --  JPEG: 8-bit grey, RGB or YCbCr, contiguous, each block a JPEG
      --  stream of its own, after the shared tables.
      if P.Compression = JPEG then
         if P.Bits /= 8 or else P.Planar or else P.Alpha /= No_Alpha
           or else not ((P.Samples = 1 and then P.Photometric = Black_Is_Zero)
                        or else (P.Samples = 3 and then P.Photometric in RGB | YCbCr))
         then
            Result := Unsupported;
            P := (others => <>);
            return;
         elsif P.Block_Width > 65_535 or else P.Block_Height > 65_535
           or else Long_Long_Integer (P.Block_Width) * Long_Long_Integer (P.Block_Height) > 2**24
         then
            Result := Too_Large;
            P := (others => <>);
            return;
         end if;
         if Tags (JPEG_Tables).Present then
            if Tags (JPEG_Tables).Size /= 1 or else Tags (JPEG_Tables).Count not in 4 .. Max_Tables then
               Result := Malformed;
               P := (others => <>);
               return;
            end if;
            P.Tables_At := Tags (JPEG_Tables).Values_At;
            P.Tables_Length := Natural (Tags (JPEG_Tables).Count);
         end if;
      end if;

      if Block_Row_Bytes (P) * Block_Groups (P) > Max_Block then
         Result := Too_Large;
         P := (others => <>);
         return;
      elsif not Valid (P) then
         Result := Malformed;
         P := (others => <>);
         return;
      end if;
      Result := Pictura.Ok;
   end Read_Page;

   ------------------------------------------------------------------------
   --  Regions
   ------------------------------------------------------------------------

   function Planes (P : Page) return Positive is (if P.Planar then P.Samples else 1)
   with Pre => Valid (P);

   --  Where block (BX, BY) of plane Plane is, and how long.
   procedure Locate
     (S : in out Source; P : Page; Plane, BX, BY : Natural; Offset, Length : out Wide; Ok : out Boolean)
   with Pre  => Valid (P) and then Plane < 8 and then BX <= Max_Side and then BY <= Max_Side,
        Post => (if Ok then Offset >= 0 and then Length >= 0)
   is
      Index : constant Wide :=
        (Wide (Plane) * Wide (P.Blocks_Down) + Wide (BY)) * Wide (P.Blocks_Across) + Wide (BX);
   begin
      Read_Number (S, P.Offsets_At + Index * Wide (P.Offsets_Size), P.Offsets_Size, P.Little_Endian, Offset, Ok);
      if Ok then
         Read_Number (S, P.Counts_At + Index * Wide (P.Counts_Size), P.Counts_Size, P.Little_Endian, Length, Ok);
      else
         Length := 0;
      end if;
   end Locate;

   function Region_Fits (P : Page; X, Y, W, H : Natural) return Boolean is
     (W >= 1 and then H >= 1 and then X < P.Width and then Y < P.Height
      and then W <= P.Width - X and then H <= P.Height - Y
      and then Wide (W) * Wide (H) <= Max_Region);

   --  Buffer_Sizes, for any compression.
   procedure Sizes
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      Compressed : out Natural;
      Block      : out Natural;
      Result     : out Status)
   with Pre => Valid (P)
   is
      Off, Len : Wide;
      Ok : Boolean;
      Row : constant Wide := Block_Row_Bytes (P);
   begin
      Compressed := 0;
      Block := 0;
      if not Region_Fits (P, X, Y, W, H) then
         Result := (if W >= 1 and then H >= 1 and then X < P.Width and then Y < P.Height
                    and then W <= P.Width - X and then H <= P.Height - Y then Too_Large else Malformed);
         return;
      end if;
      Block := Natural (if P.Compression = None then Row
                        else Row * Block_Groups (P) + (if P.Predictor = Floating then Row else 0));
      if P.Compression = None then
         Result := Pictura.Ok;
         return;
      end if;
      for Plane in 0 .. Planes (P) - 1 loop
         for BY in Y / P.Block_Height .. (Y + H - 1) / P.Block_Height loop
            for BX in X / P.Block_Width .. (X + W - 1) / P.Block_Width loop
               Locate (S, P, Plane, BX, BY, Off, Len, Ok);
               if not Ok then
                  Result := Truncated;
                  return;
               elsif Len > Wide (Natural'Last - 1) then
                  Result := Too_Large;
                  return;
               end if;
               Compressed := Natural'Max (Compressed, Natural (Len));
            end loop;
         end loop;
      end loop;
      Result := Pictura.Ok;
   end Sizes;

   procedure Buffer_Sizes
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      Compressed : out Natural;
      Block      : out Natural;
      Result     : out Status)
   is
   begin
      if P.Compression = JPEG then
         Compressed := 0;
         Block := 0;
         Result := Unsupported;   --  the coefficients' buffer is needed too
      else
         Sizes (S, P, X, Y, W, H, Compressed, Block, Result);
      end if;
   end Buffer_Sizes;

   --  A JPEG block's coefficients, at most: each component's 8x8 blocks
   --  are whole MCUs, so at most 3 more across and down than its side's
   --  eighth (sampling up to 4); and as many samples, a byte each.
   function JPEG_Coefficients (P : Page) return Natural is
     (P.Samples * 64 * ((P.Block_Width + 7) / 8 + 3) * ((P.Block_Height + 7) / 8 + 3))
   with Pre  => Valid (P) and then P.Compression = JPEG,
        Post => JPEG_Coefficients'Result <= 3 * 64 * 340_000;

   --  Its RGBA pixels, four bytes each.
   function JPEG_Pixels (P : Page) return Natural is (4 * P.Block_Width * P.Block_Height)
   with Pre  => Valid (P) and then P.Compression = JPEG,
        Post => JPEG_Pixels'Result <= 2**26;

   procedure Buffer_Sizes
     (S            : in out Source;
      P            : Page;
      X, Y, W, H   : Natural;
      Compressed   : out Natural;
      Coefficients : out Natural;
      Block        : out Natural;
      Result       : out Status)
   is
   begin
      Coefficients := 0;
      Sizes (S, P, X, Y, W, H, Compressed, Block, Result);
      if Result = Pictura.Ok and then P.Compression = JPEG then
         if Compressed > Natural'Last - Max_Tables then
            Compressed := 0;
            Block := 0;
            Result := Too_Large;
            return;
         end if;
         Compressed := Compressed + P.Tables_Length;
         Coefficients := JPEG_Coefficients (P);
         Block := JPEG_Coefficients (P) + JPEG_Pixels (P);
      end if;
   end Buffer_Sizes;

   --  FillOrder 2: the bits of each byte the other way round.
   procedure Reverse_Bits (B : in out Byte_Array) is
   begin
      for I in B'Range loop
         declare
            V : Byte := B (I);
            R : Byte := 0;
         begin
            for K in 1 .. 8 loop
               R := R * 2 + V mod 2;
               V := V / 2;
            end loop;
            B (I) := R;
         end;
      end loop;
   end Reverse_Bits;

   subtype Sample_Value is Natural range 0 .. 65_535;

   subtype U64 is Interfaces.Unsigned_64;
   subtype U128 is Interfaces.Unsigned_128;
   use type Interfaces.Unsigned_64, Interfaces.Unsigned_128;

   function Out_Max (D : Depth) return Sample_Value is (if D = Eight then 255 else 65_535);

   --  The depth a sample is read at: its own, for an unsigned integer of 16
   --  bits or fewer; 16 for every other.
   function Sample_Bits (P : Page) return Positive is
     (if P.Format = Floating_Point or else P.Bits > 16 then 16 else P.Bits)
   with Pre => Valid (P), Post => Sample_Bits'Result in 1 | 2 | 4 | 8 | 16;

   --  A floating-point sample of Bits bits (IEEE half, Adobe's 24-bit,
   --  single or double), Raw its bits: round (v * 65535) of v held to
   --  0 .. 1, a half rounded up; NaN and minus infinity give 0. Exact: in
   --  whole numbers, v being Mant / 2**K.
   function Float_Sample (Raw : U64; Bits : Natural) return Sample_Value
   with Pre => Bits in 16 | 24 | 32 | 64
   is
      M_Bits : constant Natural := (case Bits is when 16 => 10, when 24 => 16, when 32 => 23, when others => 52);
      E_Bits : constant Natural := (case Bits is when 16 => 5, when 24 => 7, when 32 => 8, when others => 11);
      Bias   : constant Natural := (case Bits is when 16 => 15, when 24 => 63, when 32 => 127, when others => 1023);
      Minus  : constant Boolean := (Raw / U64'(2)**(Bits - 1)) mod 2 = 1;
      E      : constant Natural := Natural ((Raw / U64'(2)**M_Bits) mod U64'(2)**E_Bits);
      F      : constant U64 := Raw mod U64'(2)**M_Bits;
   begin
      if E = (case Bits is when 16 => 31, when 24 => 127, when 32 => 255, when others => 2047) then
         return (if F = 0 and then not Minus then 65_535 else 0);   --  infinity, or NaN
      elsif Minus then
         return 0;            --  below 0, or minus zero
      elsif E >= Bias then
         return 65_535;       --  1 or more
      end if;
      declare
         Mant : constant U64 := (if E = 0 then F else F + U64'(2)**M_Bits);
         K    : constant Natural := Bias + M_Bits - Natural'Max (E, 1);   --  v = Mant / 2**K
      begin
         --  Mant * 65535 < 2**(M_Bits + 17): past that K, below a half.
         if K > M_Bits + 17 then
            return 0;
         end if;
         declare
            R : constant U128 :=
              Interfaces.Shift_Right (U128 (Mant) * 65_535 + Interfaces.Shift_Left (U128'(1), K - 1), K);
         begin
            return (if R > 65_535 then 65_535 else Sample_Value (R));
         end;
      end;
   end Float_Sample;

   --  Sample number Index of the row whose bytes start at Block (Row), at
   --  Sample_Bits (P): 0 when it is not in Block (which a caller's sizes
   --  rule out).
   function Sample (P : Page; Block : Byte_Array; Row : Natural; Index : Natural) return Sample_Value
   with Pre  => Valid (P),
        Post => Sample'Result < Levels (Sample_Bits (P))
   is
      At_Bit : constant Wide := Wide (Index) * Wide (P.Bits);
      Off    : constant Wide := Wide (Row) + At_Bit / 8;
      Size   : constant Positive := (if P.Bits >= 8 then P.Bits / 8 else 1);
   begin
      if Off < Wide (Block'First) or else Off + Wide (Size) - 1 > Wide (Block'Last) then
         return 0;
      end if;
      declare
         I : constant Natural := Natural (Off);
         V : Natural;
      begin
         if P.Bits >= 16 then
            declare
               Raw : U64 := 0;
            begin
               for J in 0 .. Size - 1 loop
                  Raw := Raw * 256 + U64 (Block (if P.Little_Endian then I + (Size - 1 - J) else I + J));
               end loop;
               case P.Format is
                  when Floating_Point =>
                     return Float_Sample (Raw, P.Bits);
                  when Signed_Integer =>
                     Raw := Raw xor U64'(2)**(P.Bits - 1);   --  the least becomes 0
                  when Unsigned_Integer =>
                     null;
               end case;
               return Sample_Value (U64'Min (Raw / U64'(2)**(P.Bits - 16), 65_535));
            end;
         end if;
         case P.Bits is
            when 8 =>
               V := Natural (Block (I));
            when 4 =>
               V := (if At_Bit mod 8 = 0 then Natural (Block (I)) / 16 else Natural (Block (I)) mod 16);
            when 2 =>
               V := Natural (Block (I)) / (case At_Bit mod 8 is when 0 => 64, when 2 => 16, when 4 => 4,
                                                             when others => 1) mod 4;
            when others =>
               V := Natural (Block (I)) / (case At_Bit mod 8 is
                                           when 0 => 128, when 1 => 64, when 2 => 32, when 3 => 16,
                                           when 4 => 8, when 5 => 4, when 6 => 2, when others => 1) mod 2;
         end case;
         pragma Assert (V < Levels (P.Bits));
         if P.Format = Signed_Integer then
            V := (V + Levels (P.Bits) / 2) mod Levels (P.Bits);   --  the least becomes 0
         end if;
         return V;
      end;
   end Sample;

   --  A sample read at Sample_Bits (P), at the output depth: from 16 bits
   --  to 8 the high byte, from 8 to 16 times 257, fewer bits scaled exactly.
   function Scale (P : Page; D : Depth; V : Sample_Value) return Sample_Value is
     (if Sample_Bits (P) = 16 then (if D = Eight then V / 256 else V)
      elsif Sample_Bits (P) = 8 then (if D = Sixteen then V * 257 else V)
      else V * Out_Max (D) / (Levels (Sample_Bits (P)) - 1))
   with Pre  => Valid (P) and then V < Levels (Sample_Bits (P)),
        Post => Scale'Result <= Out_Max (D);

   --  Channel Ch (0 .. 3) of the pixel at Image (Pos), at depth D.
   procedure Put (Image : in out Byte_Array; Pos : Natural; Ch : Natural; D : Depth; V : Sample_Value)
   with Pre => Ch <= 3
   is
      At_Byte : constant Wide := Wide (Pos) + Wide (Ch) * (if D = Eight then 1 else 2);
   begin
      if At_Byte < Wide (Image'First) or else At_Byte + (if D = Eight then 0 else 1) > Wide (Image'Last) then
         return;   --  cannot be: the caller's sizes rule it out
      end if;
      if D = Eight then
         Image (Natural (At_Byte)) := Byte (V mod 256);
      else
         Image (Natural (At_Byte)) := Byte (V / 256);
         Image (Natural (At_Byte) + 1) := Byte (V mod 256);
      end if;
   end Put;

   function Get (Image : Byte_Array; Pos : Natural; Ch : Natural; D : Depth) return Sample_Value
   with Pre => Ch <= 3
   is
      At_Byte : constant Wide := Wide (Pos) + Wide (Ch) * (if D = Eight then 1 else 2);
   begin
      if At_Byte < Wide (Image'First) or else At_Byte + (if D = Eight then 0 else 1) > Wide (Image'Last) then
         return 0;
      end if;
      return (if D = Eight then Natural (Image (Natural (At_Byte)))
              else Natural (Image (Natural (At_Byte))) * 256 + Natural (Image (Natural (At_Byte) + 1)));
   end Get;

   ------------------------------------------------------------------------
   --  YCbCr and L*a*b* to RGB, as libtiff's RGBA reader (tif_color.c): its
   --  tables built in single-precision floats, as Ada's Float is too, and
   --  the steps in its order, so that every rounding is the same.
   ------------------------------------------------------------------------

   --  The bounds each table's values keep: Code gives -4096 .. 4096, and Fix
   --  0 .. 131_072, so a red or blue term is within 2**20 after the shift,
   --  and a green one within 2**30 before it.
   type Luma_Table is array (0 .. 255) of Wide range -4096 .. 4096;
   type Chroma_Table is array (0 .. 255) of Wide range -2**20 .. 2**20;
   type Green_Table is array (0 .. 255) of Wide range -2**30 .. 2**30;
   subtype White_Value is Lab.White_Value;

   type Conversion is record
      Y_Tab        : Luma_Table := [others => 0];
      Cr_R, Cb_B   : Chroma_Table := [others => 0];
      Cr_G, Cb_G   : Green_Table := [others => 0];
      X0, Z0 : White_Value := 0.0;   --  the reference white, as Y0 is 100
   end record;

   --  N >> 16, rounding down (C's shift of a negative number, as GCC does it).
   function Shift_16 (N : Wide) return Wide is ((N - N mod 65_536) / 65_536)
   with Pre => N in -2**40 .. 2**40;

   subtype Byte_Value is Sample_Value range 0 .. 255;
   function Clamp_Byte (N : Wide) return Byte_Value is (if N < 0 then 0 elsif N > 255 then 255 else Natural (N));

   --  FIX (CLAMP (F, 0, 2)): (int32) ((double) F * 65536 + 0.5).
   function Fix (F : Float) return Wide is
     (if not (F > 0.0) then 0
      elsif F >= 2.0 then 131_072
      else Wide (Long_Float'Truncation (Long_Float (F) * 65_536.0 + 0.5)))
   with Post => Fix'Result in 0 .. 131_072;

   --  (int32) CLAMPw (Code2V (C, RB, RW, CR), -4096, 4096). Where the
   --  quotient is past 4096 it is 4096 (or -4096) without dividing; which
   --  is what dividing and clamping give, and keeps the division in range.
   function Code (C : Wide; RB, RW : Float; CR : Wide) return Wide
   with Pre  => C in -128 .. 255 and then RB in -128.0 .. 2.2E9 and then RW in -128.0 .. 4.4E9 and then CR in 1 .. 255,
        Post => Code'Result in -4096 .. 4096
   is
      RB_I : constant Wide := Wide (Float'Truncation (RB));
      N    : constant Float := Float (C - RB_I) * Float (CR);
      D    : constant Float := (if RW - RB = 0.0 then 1.0 else RW - RB);
   begin
      if abs N > 4096.0 * abs D then
         return (if (N > 0.0) = (D > 0.0) then 4096 else -4096);
      end if;
      declare
         Q : constant Float := Float'Max (-4096.0, Float'Min (4096.0, N / D));
      begin
         return Wide (Float'Truncation (Q));
      end;
   end Code;

   procedure Make_Conversion (P : Page; C : out Conversion)
   with Pre => Valid (P)
   is
   begin
      C := (others => <>);
      if P.Photometric = YCbCr then
         declare
            F1 : constant Float := 2.0 - 2.0 * P.Luma (0);
            D1 : constant Wide := Fix (F1);
            F2 : constant Float := P.Luma (0) * F1 / P.Luma (1);
            D2 : constant Wide := -Fix (F2);
            F3 : constant Float := 2.0 - 2.0 * P.Luma (2);
            D3 : constant Wide := Fix (F3);
            F4 : constant Float := P.Luma (2) * F3 / P.Luma (1);
            D4 : constant Wide := -Fix (F4);
         begin
            for I in 0 .. 255 loop
               declare
                  Cr : constant Wide := Code (Wide (I) - 128, P.Reference (4) - 128.0, P.Reference (5) - 128.0, 127);
                  Cb : constant Wide := Code (Wide (I) - 128, P.Reference (2) - 128.0, P.Reference (3) - 128.0, 127);
               begin
                  pragma Assert (D1 in 0 .. 131_072 and then D2 in -131_072 .. 0);
                  C.Cr_R (I) := Shift_16 (D1 * Cr + 32_768);
                  C.Cb_B (I) := Shift_16 (D3 * Cb + 32_768);
                  C.Cr_G (I) := D2 * Cr;
                  C.Cb_G (I) := D4 * Cb + 32_768;
                  C.Y_Tab (I) := Code (Wide (I), P.Reference (0), P.Reference (1), 255);
               end;
            end loop;
         end;
      elsif P.Photometric in CIELab | ICCLab then
         C.X0 := P.White_Point (0) / P.White_Point (1) * 100.0;
         C.Z0 := (1.0 - P.White_Point (0) - P.White_Point (1)) / P.White_Point (1) * 100.0;
      end if;
   end Make_Conversion;

   type RGB_Value is array (0 .. 2) of Byte_Value;
   type Pixel_Value is array (0 .. 2) of Sample_Value;   --  at 8 or 16 bits

   --  TIFFYCbCrtoRGB.
   function From_YCbCr (C : Conversion; Y, Cb, Cr : Sample_Value) return RGB_Value is
     ([Clamp_Byte (C.Y_Tab (Y) + C.Cr_R (Cr)),
       Clamp_Byte (C.Y_Tab (Y) + Shift_16 (C.Cb_G (Cb) + C.Cr_G (Cr))),
       Clamp_Byte (C.Y_Tab (Y) + C.Cb_B (Cb))])
   with Pre => Y <= 255 and then Cb <= 255 and then Cr <= 255;

   --  TIFFCIELab16ToXYZ, then TIFFXYZToRGB for libtiff's sRGB display.
   function From_Lab (C : Conversion; L : Natural; A, B : Integer) return RGB_Value
   with Pre => L <= 65_535 and then A in -32_768 .. 32_767 and then B in -32_768 .. 32_767
   is
      R : constant Lab.RGB := Lab.To_RGB (C.X0, C.Z0, L, A, B);
   begin
      return [R (0), R (1), R (2)];
   end From_Lab;

   --  A pixel's three samples as RGB, at depth D, for YCbCr and L*a*b*.
   function Converted (P : Page; C : Conversion; D : Depth; S0, S1, S2 : Sample_Value) return Pixel_Value
   with Pre => Valid (P) and then P.Photometric in YCbCr | CIELab | ICCLab
   is
      R : RGB_Value;
   begin
      case P.Photometric is
         when YCbCr =>
            R := From_YCbCr (C, Natural'Min (S0, 255), Natural'Min (S1, 255), Natural'Min (S2, 255));
         when CIELab =>
            --  (signed char) and (int16): a* and b* in two's complement.
            R := (if P.Bits = 8
                  then From_Lab (C, Natural'Min (S0, 255) * 257,
                                 (if Natural'Min (S1, 255) >= 128 then Natural'Min (S1, 255) - 256 else S1) * 256,
                                 (if Natural'Min (S2, 255) >= 128 then Natural'Min (S2, 255) - 256 else S2) * 256)
                  else From_Lab (C, S0, (if S1 >= 32_768 then S1 - 65_536 else S1),
                                 (if S2 >= 32_768 then S2 - 65_536 else S2)));
         when others =>
            --  ICC L*a*b*: a* and b* unsigned, 0 at half their range.
            R := (if P.Bits = 8
                  then From_Lab (C, Natural'Min (S0, 255) * 257, (Natural'Min (S1, 255) - 128) * 256,
                                 (Natural'Min (S2, 255) - 128) * 256)
                  else From_Lab (C, S0, S1 - 32_768, S2 - 32_768));
      end case;
      return (if D = Eight then [R (0), R (1), R (2)] else [R (0) * 257, R (1) * 257, R (2) * 257]);
   end Converted;

   type Colour_Table is array (0 .. 767) of Sample_Value;

   --  One row of a block, its bytes from Block (Row): the pixels of it
   --  inside the region (X, Y, W, H), written into Image.
   procedure Take_Row
     (P : Page; D : Depth; Map : Colour_Table; Conv : Conversion; Block : Byte_Array; Row : Natural;
      Image_Y, Plane, Block_X : Natural; X, Y, W : Natural; Image : in out Byte_Array)
   with Pre => Valid (P) and then Plane < 8 and then W <= Max_Side and then X <= Max_Side
               and then Block_X <= Max_Side * 2
   is
      Spp     : constant Positive := (if P.Planar then 1 else P.Samples);
      Base    : constant Positive := (case P.Photometric is when RGB | YCbCr | CIELab | ICCLab => 3,
                                                            when CMYK => 4, when others => 1);
      PB      : constant Wide := (if D = Eight then 4 else 8);
      First_X : constant Natural := Natural'Max (X, Block_X);
      Last_X  : constant Integer := Integer'Min (X + W, Block_X + P.Block_Width) - 1;
      L       : constant Positive := Levels (Sample_Bits (P));
      Max     : constant Sample_Value := Out_Max (D);
   begin
      if Image_Y < Y then
         return;
      end if;
      for IX in First_X .. Last_X loop
         declare
            Pos_W : constant Wide :=
              Wide (Image'First) + (Wide (Image_Y - Y) * Wide (W) + Wide (IX - X)) * PB;
            Col   : constant Natural := IX - Block_X;
         begin
            exit when Pos_W > Wide (Natural'Last) or else Pos_W < 0;
            for K in 0 .. Spp - 1 loop
               declare
                  Pos   : constant Natural := Natural (Pos_W);
                  Which : constant Natural := (if P.Planar then Plane else K);   --  the sample's number
                  V     : constant Sample_Value :=
                    (if Wide (Col) * Wide (Spp) + Wide (K) <= Wide (Natural'Last)
                     then Sample (P, Block, Row, Col * Spp + K) else 0);
               begin
                  if Which = 0 and then P.Photometric = Palette then
                     pragma Assert (L <= 256 and then V < L);
                     Put (Image, Pos, 0, D, (if D = Sixteen then Map (V) else Map (V) / 256));
                     Put (Image, Pos, 1, D, (if D = Sixteen then Map (L + V) else Map (L + V) / 256));
                     Put (Image, Pos, 2, D, (if D = Sixteen then Map (2 * L + V) else Map (2 * L + V) / 256));
                  elsif Which = 0 and then P.Photometric in White_Is_Zero | Black_Is_Zero then
                     declare
                        G : constant Sample_Value :=
                          Scale (P, D, (if P.Photometric = White_Is_Zero then L - 1 - V else V));
                     begin
                        Put (Image, Pos, 0, D, G);
                        Put (Image, Pos, 1, D, G);
                        Put (Image, Pos, 2, D, G);
                     end;
                  elsif P.Photometric = CMYK and then Which < 3 then
                     Put (Image, Pos, Which, D, Max - Scale (P, D, V));   --  what the ink leaves
                  elsif P.Photometric = CMYK and then Which = 3 then
                     --  Black darkens all three: (Max - K) * (Max - C) / Max, as libtiff.
                     declare
                        Left : constant Wide := Wide (Max - Scale (P, D, V));
                     begin
                        for Ch in 0 .. 2 loop
                           Put (Image, Pos, Ch, D,
                                Natural (Wide'Min (Wide (Max), Wide (Get (Image, Pos, Ch, D)) * Left / Wide (Max))));
                        end loop;
                     end;
                  elsif P.Photometric in YCbCr | CIELab | ICCLab then
                     --  Converted at the third sample: contiguous, read again; separate (YCbCr
                     --  only), the first two kept as they are in the pixel until then.
                     if Which = 2 then
                        declare
                           RGB : constant Pixel_Value :=
                             (if P.Planar then Converted (P, Conv, D, Get (Image, Pos, 0, D), Get (Image, Pos, 1, D), V)
                              elsif Wide (Col) * 3 + 2 <= Wide (Natural'Last)
                              then Converted (P, Conv, D, Sample (P, Block, Row, Col * 3),
                                              Sample (P, Block, Row, Col * 3 + 1), V)
                              else [0, 0, 0]);
                        begin
                           for Ch in 0 .. 2 loop
                              Put (Image, Pos, Ch, D, RGB (Ch));
                           end loop;
                        end;
                     elsif P.Planar then
                        Put (Image, Pos, Natural'Min (Which, 3), D, V);
                     end if;
                  elsif Which < Base then
                     Put (Image, Pos, Which, D, Scale (P, D, V));
                  elsif Which = Base and then P.Alpha /= No_Alpha then
                     Put (Image, Pos, 3, D, Scale (P, D, V));
                  end if;
               end;
            end loop;
            if P.Alpha = No_Alpha and then (not P.Planar or else Plane = 0) then
               Put (Image, Natural (Pos_W), 3, D, Out_Max (D));
            end if;
         end;
      end loop;
   end Take_Row;

   --  One row of units of a subsampled YCbCr block, from Block (Row): the
   --  pixels of its Group_Rows (P) image rows, from Group_Y, that are inside
   --  the region (X, Y, W, H) and the block's Rows (its image rows end at
   --  Block_End), written into Image. Each unit's Cb and Cr serve all its
   --  pixels, as libtiff gives them.
   procedure Take_Units
     (P : Page; D : Depth; Conv : Conversion; Block : Byte_Array; Row : Natural;
      Group_Y, Block_End, Block_X : Natural; X, Y, W, H : Natural; Image : in out Byte_Array)
   with Pre => Valid (P) and then Subsampled (P) and then W <= Max_Side and then X <= Max_Side
               and then H <= Max_Side and then Y <= Max_Side and then Block_X <= Max_Side * 2
               and then Group_Y <= Max_Side * 2 and then Block_End <= Max_Side * 2
   is
      SA      : constant Positive := P.Sub_Across;
      Unit    : constant Positive := SA * P.Sub_Down + 2;
      PB      : constant Wide := (if D = Eight then 4 else 8);
      First_X : constant Natural := Natural'Max (X, Block_X);
      Last_X  : constant Integer := Integer'Min (X + W, Block_X + P.Block_Width) - 1;
   begin
      for J in 0 .. P.Sub_Down - 1 loop
         declare
            Image_Y : constant Natural := Group_Y + J;
         begin
            if Image_Y >= Y and then Image_Y < Y + H and then Image_Y <= Block_End then
               for IX in First_X .. Last_X loop
                  declare
                     Col    : constant Natural := IX - Block_X;
                     Pos_W  : constant Wide :=
                       Wide (Image'First) + (Wide (Image_Y - Y) * Wide (W) + Wide (IX - X)) * PB;
                     At_W   : constant Wide := Wide (Row) + Wide (Col / SA) * Wide (Unit);
                  begin
                     exit when Pos_W > Wide (Natural'Last) or else Pos_W < 0
                       or else At_W < Wide (Block'First) or else At_W + Wide (Unit) - 1 > Wide (Block'Last);
                     declare
                        At_U : constant Natural := Natural (At_W);
                        RGB  : constant Pixel_Value :=
                          Converted (P, Conv, D, Natural (Block (At_U + J * SA + Col mod SA)),
                                     Natural (Block (At_U + SA * P.Sub_Down)),
                                     Natural (Block (At_U + SA * P.Sub_Down + 1)));
                     begin
                        for Ch in 0 .. 2 loop
                           Put (Image, Natural (Pos_W), Ch, D, RGB (Ch));
                        end loop;
                        Put (Image, Natural (Pos_W), 3, D, Out_Max (D));
                     end;
                  end;
               end loop;
            end if;
         end;
      end loop;
   end Take_Units;

   --  Undo the horizontal predictor in the row at Block (Row): each sample
   --  the sum, modulo its range, of itself and the one Spp before it.
   procedure Undo_Predictor (P : Page; Block : in out Byte_Array; Row : Natural)
   with Pre => Valid (P)
   is
      Spp   : constant Positive := (if P.Planar then 1 else P.Samples);
      Count : constant Wide := Wide (P.Block_Width) * Wide (Spp);
      Size  : constant Positive := (if P.Bits >= 8 then P.Bits / 8 else 1);
   begin
      if P.Bits not in 8 | 16 | 32 | 64 or else Wide (Row) + Count * Wide (Size) - 1 > Wide (Block'Last)
        or else Row < Block'First
      then
         return;   --  cannot be: Valid and the caller's sizes rule it out
      end if;
      for I in Spp .. Natural (Count) - 1 loop
         declare
            A     : constant Natural := Row + Size * I;
            B     : constant Natural := Row + Size * (I - Spp);
            Carry : Natural := 0;
         begin
            --  Byte by byte from the least significant.
            for J in 0 .. Size - 1 loop
               pragma Loop_Invariant (Carry <= 1);
               declare
                  At_J : constant Natural := (if P.Little_Endian then J else Size - 1 - J);
                  Sum  : constant Natural := Natural (Block (A + At_J)) + Natural (Block (B + At_J)) + Carry;
               begin
                  Block (A + At_J) := Byte (Sum mod 256);
                  Carry := Sum / 256;
               end;
            end loop;
         end;
      end loop;
   end Undo_Predictor;

   --  Undo the floating-point predictor in the row at Block (Row), the
   --  row's length of Block from Spare free to use (as libtiff's fpAcc):
   --  the row's bytes summed Spp
   --  apart, which gives each sample's bytes in planes, the high bytes of
   --  every sample first; then the planes put back together, in the file's
   --  byte order.
   procedure Undo_Float_Predictor (P : Page; Block : in out Byte_Array; Row : Natural; Spare : Natural)
   with Pre => Valid (P)
   is
      Spp   : constant Positive := (if P.Planar then 1 else P.Samples);
      Count : constant Wide := Wide (P.Block_Width) * Wide (Spp);
      Size  : constant Positive := (if P.Bits >= 8 then P.Bits / 8 else 1);
      N     : constant Wide := Count * Wide (Size);
   begin
      if P.Bits not in 16 | 24 | 32 | 64 or else Wide (Row) + N - 1 > Wide (Block'Last)
        or else Row < Block'First or else Spare < Block'First or else Wide (Spare) + N - 1 > Wide (Block'Last)
        or else (Wide (Spare) <= Wide (Row) + N - 1 and then Wide (Row) <= Wide (Spare) + N - 1)
      then
         return;   --  cannot be: Valid and the caller's sizes rule it out
      end if;
      for I in Spp .. Natural (N) - 1 loop
         Block (Row + I) := Block (Row + I) + Block (Row + I - Spp);
      end loop;
      for I in 0 .. Natural (N) - 1 loop
         Block (Spare + I) := Block (Row + I);
      end loop;
      for C in 0 .. Natural (Count) - 1 loop
         for J in 0 .. Size - 1 loop   --  J = 0: the high byte
            Block (Row + Size * C + (if P.Little_Endian then Size - 1 - J else J)) :=
              Block (Spare + J * Natural (Count) + C);
         end loop;
      end loop;
   end Undo_Float_Predictor;

   procedure Decode_Region
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      D          : Depth;
      Compressed : in out Byte_Array;
      Block      : in out Byte_Array;
      Image      : in out Byte_Array;
      Result     : out Status)
   is
      Row_Bytes : constant Wide := Block_Row_Bytes (P);
      PB        : constant Wide := (if D = Eight then 4 else 8);
      Map       : Colour_Table := [others => 0];
      Conv      : Conversion;
      Ok        : Boolean;
      Off, Len  : Wide;
      Got       : Natural;
   begin
      Result := Pictura.Ok;
      if P.Compression = JPEG then
         Result := Unsupported;   --  the coefficients' buffer is needed too
         return;
      elsif not Region_Fits (P, X, Y, W, H) then
         Result := Malformed;
         return;
      elsif Wide (Image'Length) < Wide (W) * Wide (H) * PB
        or else Wide (Block'Length) < (if P.Compression = None then Row_Bytes
                                       else Row_Bytes * Block_Groups (P)
                                            + (if P.Predictor = Floating then Row_Bytes else 0))
      then
         Result := Too_Small;
         return;
      end if;
      pragma Assert (Row_Bytes >= 1 and then Row_Bytes <= Max_Block);
      Make_Conversion (P, Conv);

      if P.Photometric = Palette then
         for I in 0 .. 3 * Levels (P.Bits) - 1 loop
            declare
               V : Wide;
            begin
               Read_Number (S, P.Colour_Map_At + 2 * Wide (I), 2, P.Little_Endian, V, Ok);
               if not Ok or else V > 65_535 then
                  Result := Truncated;
                  return;
               end if;
               Map (I) := Natural (V);
            end;
         end loop;
      end if;

      for Plane in 0 .. Planes (P) - 1 loop
         for BY in Y / P.Block_Height .. (Y + H - 1) / P.Block_Height loop
            for BX in X / P.Block_Width .. (X + W - 1) / P.Block_Width loop
               declare
                  --  The block's first image row and column: inside the image, as
                  --  the loops' bounds make them (clamped only for the prover).
                  Top_W : constant Wide := Wide (BY) * Wide (P.Block_Height);
                  Left  : constant Wide := Wide (BX) * Wide (P.Block_Width);
                  Top   : constant Natural := (if Top_W <= Wide (P.Height) then Natural (Top_W) else P.Height);
                  Block_X : constant Natural := (if Left <= Wide (P.Width) then Natural (Left) else P.Width);
                  --  The rows it holds: a strip at the image's foot may be shorter.
                  Rows : constant Natural :=
                    (if P.Block_Width = P.Width and then P.Blocks_Across = 1
                     then Natural'Min (P.Block_Height, P.Height - Natural'Min (Top, P.Height))
                     else P.Block_Height);
                  RB   : constant Natural := Natural (Row_Bytes);
                  --  Its groups of rows (each one row, but for subsampled YCbCr).
                  G    : constant Positive := Group_Rows (P);
                  Need : constant Natural := Natural (Wide ((Rows + G - 1) / G) * Row_Bytes);
                  First_Row : constant Natural := Natural'Max (Y, Top) - Top;
                  Last_Row  : constant Integer := Integer'Min (Y + H, Top + Rows) - 1 - Top;
                  First_Group : constant Natural := First_Row / G;
                  Last_Group  : constant Integer := (if Last_Row < 0 then -1 else Last_Row / G);

                  --  Group R, its bytes from Block (Row_First), into Image.
                  procedure Take (R : Natural; Row_First : Natural) is
                  begin
                     if Subsampled (P) then
                        Take_Units (P, D, Conv, Block, Row_First, Top + R * G, Top + Rows - 1, Block_X, X, Y, W, H,
                                    Image);
                     else
                        Take_Row (P, D, Map, Conv, Block, Row_First, Top + R, Plane, Block_X, X, Y, W, Image);
                     end if;
                  end Take;
               begin
                  if P.Compression /= None and then Wide (Need) > Wide (Block'Length) then
                     Result := Too_Small;   --  cannot be: Block holds a whole block
                     return;
                  end if;
                  Locate (S, P, Plane, BX, BY, Off, Len, Ok);
                  if not Ok or else Off > 2**62 then
                     Result := Truncated;
                     return;
                  end if;
                  if P.Compression = None then
                     --  Only the groups the region needs, one at a time.
                     for R in First_Group .. Last_Group loop
                        declare
                           Row_At : constant Wide := Off + Wide (R) * Row_Bytes;
                           Into   : Byte_Array renames Block (Block'First .. Block'First + RB - 1);
                        begin
                           if Row_At > 2**62 then
                              Result := Truncated;
                              return;
                           end if;
                           Read_At (S, Row_At, Into, Got);
                           if Got /= RB then
                              Result := Truncated;
                              return;
                           end if;
                           if P.Fill_Reversed then
                              Reverse_Bits (Into);
                           end if;
                           Take (R, Block'First);
                        end;
                     end loop;
                  else
                     if Len > Wide (Compressed'Length) then
                        Result := Too_Small;
                        return;
                     elsif Len = 0 then
                        Result := Truncated;
                        return;
                     end if;
                     declare
                        N        : constant Positive := Positive (Len);
                        Produced : Natural := 0;
                        Unpacked : Status := Pictura.Ok;
                        Into     : Byte_Array renames Compressed (Compressed'First .. Compressed'First + N - 1);
                        Out_Rows : Byte_Array renames Block (Block'First .. Block'First + Need - 1);
                     begin
                        Read_At (S, Off, Into, Got);
                        if Got /= N then
                           Result := Truncated;
                           return;
                        end if;
                        if P.Fill_Reversed then
                           Reverse_Bits (Into);
                        end if;
                        case P.Compression is
                           when LZW =>
                              Pictura.LZW.Decompress (Into, Out_Rows, Produced, Unpacked);
                           when Deflate =>
                              if Into'Last > Max_Input then
                                 Unpacked := Too_Large;
                              else
                                 Inflate.Decompress (Into, Into'First, Into'Last, Inflate.Plain, Out_Rows, Produced,
                                                     Unpacked);
                              end if;
                              if Unpacked = Too_Small then
                                 Unpacked := Pictura.Ok;   --  more than the block: the rest is ignored
                                 Produced := Need;
                              end if;
                           when PackBits =>
                              Pictura.LZW.Unpack_Bits (Into, Out_Rows, Produced, Unpacked);
                           when Fax_RLE | Fax_G3 | Fax_G4 =>
                              if Into'Length > Fax.Max_Bytes or else P.Block_Width not in 1 .. Fax.Max_Width
                                or else Wide (Rows) * Wide (Fax.Row_Bytes (P.Block_Width)) > Wide (Need)
                              then
                                 Unpacked := Too_Large;   --  cannot be for the width: Max_Side
                              else
                                 Fax.Decompress (Into, Out_Rows, P.Block_Width, Rows,
                                                 (case P.Compression is
                                                     when Fax_RLE => Fax.Huffman_RLE,
                                                     when Fax_G3 => Fax.Group_3,
                                                     when others => Fax.Group_4),
                                                 P.Fax_2D, Produced, Unpacked);
                              end if;
                           when None | JPEG =>   --  JPEG: refused above
                              null;
                        end case;
                        if Unpacked /= Pictura.Ok then
                           Result := Unpacked;
                           return;
                        elsif Produced < Need then
                           Result := Truncated;
                           return;
                        end if;
                        for R in First_Group .. Last_Group loop
                           declare
                              Row_First : constant Natural :=
                                Natural (Wide'Min (Wide (Block'First) + Wide (R) * Row_Bytes, Wide (Block'Last)));
                           begin
                              case P.Predictor is
                                 when Horizontal =>
                                    Undo_Predictor (P, Block, Row_First);
                                 when Floating =>
                                    --  The row more the caller gave, past the block.
                                    Undo_Float_Predictor (P, Block, Row_First, Block'First + Need);
                                 when No_Predictor =>
                                    null;
                              end case;
                              Take (R, Row_First);
                           end;
                        end loop;
                     end;
                  end if;
               end;
            end loop;
         end loop;
      end loop;

      --  Premultiplied alpha, undone at the output depth.
      if P.Alpha = Associated then
         for I in 0 .. W * H - 1 loop
            declare
               Pos : constant Wide := Wide (Image'First) + Wide (I) * PB;
            begin
               exit when Pos > Wide (Natural'Last);
               declare
                  A : constant Sample_Value := Get (Image, Natural (Pos), 3, D);
               begin
                  for Ch in 0 .. 2 loop
                     Put (Image, Natural (Pos), Ch, D,
                          (if A = 0 then 0
                           else Natural (Wide'Min (Wide (Out_Max (D)),
                                 (Wide (Get (Image, Natural (Pos), Ch, D)) * Wide (Out_Max (D)) + Wide (A / 2))
                                 / Wide (A)))));
                  end loop;
               end;
            end;
         end loop;
      end if;
   end Decode_Region;

   procedure Decode_Region
     (S            : in out Source;
      P            : Page;
      X, Y, W, H   : Natural;
      D            : Depth;
      Compressed   : in out Byte_Array;
      Coefficients : in out Pictura.JPEG.Coefficient_Array;
      Block        : in out Byte_Array;
      Image        : in out Byte_Array;
      Result       : out Status)
   is
      PB     : constant Wide := (if D = Eight then 4 else 8);
      TL      : constant Natural := P.Tables_Length;
      Got     : Natural;
      Data_Start : Natural;
   begin
      if P.Compression /= JPEG then
         Decode_Region (S, P, X, Y, W, H, D, Compressed, Block, Image, Result);
         return;
      elsif not Region_Fits (P, X, Y, W, H) then
         Result := Malformed;
         return;
      elsif Wide (Image'Length) < Wide (W) * Wide (H) * PB
        or else Coefficients'Length < JPEG_Coefficients (P)
        or else Wide (Block'Length) < Wide (JPEG_Coefficients (P)) + Wide (JPEG_Pixels (P))
        or else Compressed'Length < TL + 4   --  the tables and a stream of at least SOI and EOI
      then
         Result := Too_Small;
         return;
      elsif TL in 1 .. 3 then
         Result := Malformed;   --  tables are at least an SOI and an EOI
         return;
      end if;

      --  The tables, then each block's stream read over their EOI: its own
      --  SOI made fill bytes (FF FF), which a JPEG reader passes over.
      if TL > 0 then
         pragma Assert (Compressed'First + TL - 1 <= Compressed'Last);
         Read_At (S, P.Tables_At, Compressed (Compressed'First .. Compressed'First + TL - 1), Got);
         if Got /= TL then
            Result := Truncated;
            return;
         elsif Compressed (Compressed'First) /= 16#FF# or else Compressed (Compressed'First + 1) /= 16#D8#
           or else Compressed (Compressed'First + TL - 2) /= 16#FF#
           or else Compressed (Compressed'First + TL - 1) /= 16#D9#
         then
            Result := Malformed;   --  not a stream of tables, SOI to EOI
            return;
         end if;
      end if;

      --  Where each block's stream goes: over the tables' EOI.
      Data_Start := Compressed'First;
      if TL >= 4 then
         pragma Assert (TL - 2 <= Compressed'Last - Compressed'First);
         Data_Start := Data_Start + (TL - 2);
      end if;
      pragma Assert (Data_Start in Compressed'Range);
      for BY in Y / P.Block_Height .. (Y + H - 1) / P.Block_Height loop
         for BX in X / P.Block_Width .. (X + W - 1) / P.Block_Width loop
            declare
               Top_W   : constant Wide := Wide (BY) * Wide (P.Block_Height);
               Left_W  : constant Wide := Wide (BX) * Wide (P.Block_Width);
               Top     : constant Natural := (if Top_W <= Wide (P.Height) then Natural (Top_W) else P.Height);
               Left    : constant Natural := (if Left_W <= Wide (P.Width) then Natural (Left_W) else P.Width);
               --  The rows and columns of the block inside the image.
               Rows    : constant Natural := Natural'Min (P.Block_Height, P.Height - Top);
               Cols    : constant Natural := Natural'Min (P.Block_Width, P.Width - Left);
               At_Data   : constant Natural := Data_Start;
               Planes_At : constant Natural := Block'First;
               Pixels_At : constant Natural := Block'First + JPEG_Coefficients (P);
               Off, Len  : Wide;
               Ok        : Boolean;
               Hd        : Pictura.JPEG.Header;
               Status_J  : Status;
            begin
               Locate (S, P, 0, BX, BY, Off, Len, Ok);
               if not Ok or else Off > 2**62 then
                  Result := Truncated;
                  return;
               elsif Len < 4 then
                  Result := (if Len = 0 then Truncated else Malformed);
                  return;
               elsif Len > Wide (Compressed'Last) - Wide (At_Data) + 1 then
                  Result := Too_Small;
                  return;
               elsif Wide (At_Data) + Len - 1 > Max_Input then
                  Result := Too_Large;
                  return;
               end if;
               declare
                  N    : constant Positive := Positive (Len);
                  Data : Byte_Array renames Compressed (At_Data .. At_Data + N - 1);
               begin
                  Read_At (S, Off, Data, Got);
                  if Got /= N then
                     Result := Truncated;
                     return;
                  elsif Data (Data'First) /= 16#FF# or else Data (Data'First + 1) /= 16#D8# then
                     Result := Malformed;   --  not a JPEG stream
                     return;
                  end if;
                  if TL > 0 then
                     Data (Data'First + 1) := 16#FF#;
                  end if;
                  declare
                     Whole : Byte_Array renames Compressed (Compressed'First .. At_Data + N - 1);
                  begin
                     Pictura.JPEG.Read_Header (Whole, Hd, Status_J);
                     if Status_J /= Pictura.Ok then
                        Result := Status_J;
                        return;
                     elsif Hd.Components /= P.Samples or else Hd.Precision /= 8
                       or else Hd.Width not in Cols .. P.Block_Width or else Hd.Height not in Rows .. P.Block_Height
                     then
                        Result := Malformed;   --  not the block the page describes
                        return;
                     end if;
                     Pictura.JPEG.Decode
                       (Whole, Coefficients,
                        Block (Planes_At .. Pixels_At - 1),
                        Block (Pixels_At .. Pixels_At + JPEG_Pixels (P) - 1), Hd, Status_J);
                  end;
                  if Status_J /= Pictura.Ok then
                     Result := (if Status_J = Too_Small then Malformed else Status_J);
                     return;
                  elsif Hd.Width not in Cols .. P.Block_Width or else Hd.Height not in Rows .. P.Block_Height then
                     Result := Malformed;
                     return;
                  end if;
               end;

               --  The region's part of the block, from its RGBA.
               for IY in Natural'Max (Y, Top) .. Natural'Min (Y + H, Top + Rows) - 1 loop
                  for IX in Natural'Max (X, Left) .. Natural'Min (X + W, Left + Cols) - 1 loop
                     declare
                        From : constant Wide :=
                          Wide (Pixels_At) + (Wide (IY - Top) * Wide (Hd.Width) + Wide (IX - Left)) * 4;
                        To   : constant Wide :=
                          Wide (Image'First) + (Wide (IY - Y) * Wide (W) + Wide (IX - X)) * PB;
                     begin
                        if From + 3 > Wide (Block'Last) or else To + PB - 1 > Wide (Image'Last) then
                           Result := Malformed;   --  cannot be: the sizes rule it out
                           return;
                        end if;
                        for Ch in 0 .. 3 loop
                           declare
                              V : constant Sample_Value := Sample_Value (Block (Natural (From) + Ch));
                           begin
                              Put (Image, Natural (To), Ch, D, (if D = Eight then V else V * 257));
                           end;
                        end loop;
                     end;
                  end loop;
               end loop;
            end;
         end loop;
      end loop;
      Result := Pictura.Ok;
   end Decode_Region;

end Pictura.TIFF;
