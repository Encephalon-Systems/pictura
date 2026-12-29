with Pictura.Inflate;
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
         when 16 | 18 => 8,    --  LONG8, IFD8
         when others => 0);

   --  2**Bits for a sample's depth: a table the prover reads more easily.
   function Levels (Bits : Natural) return Positive is
     (case Bits is when 1 => 2, when 2 => 4, when 4 => 16, when 8 => 256, when others => 65_536);

   type Tag_Entry is record
      Present   : Boolean := False;
      Size      : Natural := 0;          --  of one value
      Count     : Wide := 0;
      Values_At : File_Offset := 0;
   end record;

   type Tag_Name is
     (Width, Height, Bits, Compression, Photometric, Fill_Order, Strip_Offsets, Orientation, Samples,
      Rows_Per_Strip, Strip_Counts, Planar, Predictor, Colour_Map, Tile_Width, Tile_Height, Tile_Offsets,
      Tile_Counts, Extra_Samples, Sample_Format);

   Tag_Number : constant array (Tag_Name) of Wide :=
     [Width => 256, Height => 257, Bits => 258, Compression => 259, Photometric => 262, Fill_Order => 266,
      Strip_Offsets => 273, Orientation => 274, Samples => 277, Rows_Per_Strip => 278, Strip_Counts => 279,
      Planar => 284, Predictor => 317, Colour_Map => 320, Tile_Width => 322, Tile_Height => 323,
      Tile_Offsets => 324, Tile_Counts => 325, Extra_Samples => 338, Sample_Format => 339];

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
      Pred_V, Tile_W_V, Tile_H_V, Extra_V, Format_V : Wide := 0;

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
                     if Type_Size (Typ) = 0 or else N < 1 or else N > 2**31 then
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
                     Tags (T) := (Present => True, Size => Type_Size (Typ), Count => N, Values_At => Off);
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
         Get (Tile_Width, 0, Tile_W_V);
         Get (Tile_Height, 0, Tile_H_V);
         Get (Extra_Samples, 0, Extra_V);
         Get (Sample_Format, 1, Format_V);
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
         elsif Samples_V not in 1 .. 8 or else Bits_V not in 1 | 2 | 4 | 8 | 16 then
            Result := (if Samples_V in 1 .. 8 and then Bits_V in 1 .. 64 then Unsupported else Malformed);
            return;
         elsif Format_V /= 1 then
            Result := Unsupported;   --  signed or floating-point samples
            return;
         end if;

         --  Every sample has the same depth.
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

         case Comp_V is
            when 1 => P.Compression := None;
            when 5 => P.Compression := LZW;
            when 8 | 32_946 => P.Compression := Deflate;
            when 32_773 => P.Compression := PackBits;
            when others =>
               Result := Unsupported;   --  CCITT, JPEG, zstd and the rest
               return;
         end case;

         if Pred_V = 2 then
            if P.Bits not in 8 | 16 then
               Result := Malformed;
               return;
            end if;
            P.Predictor := P.Compression in LZW | Deflate;   --  as libtiff: only with these
         elsif Pred_V /= 1 then
            Result := Unsupported;   --  the floating-point predictor
            return;
         end if;
         Result := Pictura.Ok;
      end Read_Coding;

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
               when others =>
                  Result := Unsupported;   --  CMYK, YCbCr, Lab, masks
                  return;
            end case;
            Base := (if P.Photometric = RGB then 3 else 1);
            if P.Samples < Base
              or else (P.Photometric = RGB and then P.Bits < 8)
              or else (P.Photometric = Palette and then (P.Bits > 8 or else P.Samples /= 1))
            then
               Result := (if P.Samples < Base then Malformed else Unsupported);
               return;
            end if;
            if P.Samples > Base then
               P.Alpha := (case Extra_V is
                              when 1 => Associated, when 2 => Unassociated, when others => No_Alpha);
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

      if Block_Row_Bytes (P) * Wide (P.Block_Height) > Max_Block then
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

   procedure Buffer_Sizes
     (S          : in out Source;
      P          : Page;
      X, Y, W, H : Natural;
      Compressed : out Natural;
      Block      : out Natural;
      Result     : out Status)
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
      Block := Natural (if P.Compression = None then Row else Row * Wide (P.Block_Height));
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

   function Out_Max (D : Depth) return Sample_Value is (if D = Eight then 255 else 65_535);

   --  Sample number Index of the row whose bytes start at Block (Row): 0
   --  when it is not in Block (which a caller's sizes rule out).
   function Sample (P : Page; Block : Byte_Array; Row : Natural; Index : Natural) return Sample_Value
   with Pre  => Valid (P),
        Post => Sample'Result < Levels (P.Bits)
   is
      At_Bit : constant Wide := Wide (Index) * Wide (P.Bits);
      Off    : constant Wide := Wide (Row) + At_Bit / 8;
   begin
      if Off < Wide (Block'First) or else Off + (if P.Bits = 16 then 1 else 0) > Wide (Block'Last) then
         return 0;
      end if;
      declare
         I : constant Natural := Natural (Off);
      begin
         case P.Bits is
            when 16 =>
               return (if P.Little_Endian then Natural (Block (I + 1)) * 256 + Natural (Block (I))
                       else Natural (Block (I)) * 256 + Natural (Block (I + 1)));
            when 8 =>
               return Natural (Block (I));
            when 4 =>
               return (if At_Bit mod 8 = 0 then Natural (Block (I)) / 16 else Natural (Block (I)) mod 16);
            when 2 =>
               return Natural (Block (I)) / (case At_Bit mod 8 is when 0 => 64, when 2 => 16, when 4 => 4,
                                                                  when others => 1) mod 4;
            when others =>
               return Natural (Block (I)) / (case At_Bit mod 8 is
                                                when 0 => 128, when 1 => 64, when 2 => 32, when 3 => 16,
                                                when 4 => 8, when 5 => 4, when 6 => 2, when others => 1) mod 2;
         end case;
      end;
   end Sample;

   --  A sample of P.Bits bits at the output depth: from 16 bits to 8 the
   --  high byte, from 8 to 16 times 257, fewer bits scaled exactly.
   function Scale (P : Page; D : Depth; V : Sample_Value) return Sample_Value is
     (if P.Bits = 16 then (if D = Eight then V / 256 else V)
      elsif P.Bits = 8 then (if D = Sixteen then V * 257 else V)
      else V * Out_Max (D) / (Levels (P.Bits) - 1))
   with Pre => Valid (P) and then V < Levels (P.Bits);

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

   type Colour_Table is array (0 .. 767) of Sample_Value;

   --  One row of a block, its bytes from Block (Row): the pixels of it
   --  inside the region (X, Y, W, H), written into Image.
   procedure Take_Row
     (P : Page; D : Depth; Map : Colour_Table; Block : Byte_Array; Row : Natural;
      Image_Y, Plane, Block_X : Natural; X, Y, W : Natural; Image : in out Byte_Array)
   with Pre => Valid (P) and then Plane < 8 and then W <= Max_Side and then X <= Max_Side
               and then Block_X <= Max_Side * 2
   is
      Spp     : constant Positive := (if P.Planar then 1 else P.Samples);
      Base    : constant Positive := (if P.Photometric = RGB then 3 else 1);
      PB      : constant Wide := (if D = Eight then 4 else 8);
      First_X : constant Natural := Natural'Max (X, Block_X);
      Last_X  : constant Integer := Integer'Min (X + W, Block_X + P.Block_Width) - 1;
      L       : constant Positive := Levels (P.Bits);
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

   --  Undo the horizontal predictor in the row of Count samples at Block (Row).
   procedure Undo_Predictor (P : Page; Block : in out Byte_Array; Row : Natural)
   with Pre => Valid (P)
   is
      Spp   : constant Positive := (if P.Planar then 1 else P.Samples);
      Count : constant Wide := Wide (P.Block_Width) * Wide (Spp);
      Size  : constant Wide := (if P.Bits = 16 then 2 else 1);
   begin
      if P.Bits not in 8 | 16 or else Wide (Row) + Count * Size - 1 > Wide (Block'Last)
        or else Row < Block'First
      then
         return;   --  cannot be: Valid and the caller's sizes rule it out
      end if;
      for I in Spp .. Natural (Count) - 1 loop
         if P.Bits = 8 then
            Block (Row + I) := Block (Row + I) + Block (Row + I - Spp);
         else
            declare
               A   : constant Natural := Row + 2 * I;
               B   : constant Natural := Row + 2 * (I - Spp);
               Sum : constant Natural :=
                 (if P.Little_Endian
                  then (Natural (Block (A + 1)) * 256 + Natural (Block (A))
                        + Natural (Block (B + 1)) * 256 + Natural (Block (B))) mod 65_536
                  else (Natural (Block (A)) * 256 + Natural (Block (A + 1))
                        + Natural (Block (B)) * 256 + Natural (Block (B + 1))) mod 65_536);
            begin
               if P.Little_Endian then
                  Block (A) := Byte (Sum mod 256);
                  Block (A + 1) := Byte (Sum / 256);
               else
                  Block (A) := Byte (Sum / 256);
                  Block (A + 1) := Byte (Sum mod 256);
               end if;
            end;
         end if;
      end loop;
   end Undo_Predictor;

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
      Ok        : Boolean;
      Off, Len  : Wide;
      Got       : Natural;
   begin
      Result := Pictura.Ok;
      if not Region_Fits (P, X, Y, W, H) then
         Result := Malformed;
         return;
      elsif Wide (Image'Length) < Wide (W) * Wide (H) * PB
        or else Wide (Block'Length) < (if P.Compression = None then Row_Bytes else Row_Bytes * Wide (P.Block_Height))
      then
         Result := Too_Small;
         return;
      end if;
      pragma Assert (Row_Bytes >= 1 and then Row_Bytes <= Max_Block);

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
                  Need : constant Natural := Natural (Wide (Rows) * Row_Bytes);
                  First_Row : constant Natural := Natural'Max (Y, Top) - Top;
                  Last_Row  : constant Integer := Integer'Min (Y + H, Top + Rows) - 1 - Top;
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
                     --  Only the rows the region needs, one at a time.
                     for R in First_Row .. Last_Row loop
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
                           Take_Row (P, D, Map, Block, Block'First, Top + R, Plane, Block_X, X, Y, W,
                                     Image);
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
                           when None =>
                              null;
                        end case;
                        if Unpacked /= Pictura.Ok then
                           Result := Unpacked;
                           return;
                        elsif Produced < Need then
                           Result := Truncated;
                           return;
                        end if;
                        for R in First_Row .. Last_Row loop
                           declare
                              Row_First : constant Natural :=
                                Natural (Wide'Min (Wide (Block'First) + Wide (R) * Row_Bytes, Wide (Block'Last)));
                           begin
                              if P.Predictor then
                                 Undo_Predictor (P, Block, Row_First);
                              end if;
                              Take_Row (P, D, Map, Block, Row_First, Top + R, Plane, Block_X, X, Y, W,
                                        Image);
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

end Pictura.TIFF;
