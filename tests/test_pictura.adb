--  test_pictura: run from the repository's top folder.
--
--  zlib: every stream of tests/data/zlib (made by tools/make_zlib_cases.py
--  from the reference zlib) gives its status and, when well formed, exactly
--  its input back.
--
--  PNG: every image of PngSuite (tests/data/pngsuite) gives the pixels
--  pypng reads (tools/make_png_expected.py), and each file pypng refuses,
--  the suite's broken ones, is refused.
--
--  JPEG: every file of tests/data/jpeg (written by libjpeg-turbo's cjpeg,
--  tools/make_jpeg_cases.py) gives exactly the pixels libjpeg-turbo's djpeg
--  makes (their CRC-32), or the status it must.
--
--  GIF: every file of tests/data/gif (tools/make_gif_cases.py: written by
--  Pillow, ImageMagick and by hand) gives the first image's pixels Pillow
--  reads, by Pictura's rules, or is refused as it must be.
--
--  Hostile files: each PngSuite image damaged at random, its CRCs then made
--  right again so the damage reaches inflate, the filters and the pixels.
--  Any exception is a failure (and with PICTURA_CONTRACTS=on, any broken
--  contract).
with Ada.Command_Line;
with Ada.Directories;
with Ada.Exceptions;
with Interfaces;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO; use Ada.Text_IO;
with Ada.Unchecked_Deallocation;
with Pictura;     use Pictura;
with Pictura.Checksums;
with Pictura.Inflate;
with Pictura.PNG;
with Pictura.JPEG;
with Pictura.TIFF;
with Pictura.GIF;

procedure Test_Pictura is

   Failures : Natural := 0;
   Verbose  : constant Boolean := Ada.Command_Line.Argument_Count > 0;

   procedure Expect (Ok : Boolean; What : String) is
   begin
      if not Ok then
         Put_Line ("FAIL " & What);
         Failures := Failures + 1;
      elsif Verbose then
         Put_Line ("ok   " & What);
      end if;
   end Expect;

   type Bytes_Access is access Byte_Array;
   procedure Free is new Ada.Unchecked_Deallocation (Byte_Array, Bytes_Access);

   function Read (Path : String) return Bytes_Access is
      package SIO renames Ada.Streams.Stream_IO;
      F : SIO.File_Type;
      N : constant Natural := Natural (Ada.Directories.Size (Path));
      R : constant Bytes_Access := new Byte_Array (0 .. N - 1);
   begin
      SIO.Open (F, SIO.In_File, Path);
      Byte_Array'Read (SIO.Stream (F), R.all);
      SIO.Close (F);
      return R;
   end Read;

   function Image (S : Status) return String is
     (case S is
         when Ok => "ok", when Truncated => "truncated", when Malformed => "malformed",
         when Bad_Checksum => "bad_checksum", when Unsupported => "unsupported",
         when Too_Large => "too_large", when Too_Small => "too_small");

   procedure Test_Checksums is
      use type Checksums.Word;
      Text : constant Byte_Array := [for C of String'("123456789") => Character'Pos (C)];
   begin
      --  The check values every CRC-32 and Adler-32 description gives.
      Expect (Checksums.CRC_Final (Checksums.CRC_Update (Checksums.CRC_Initial, Text)) = 16#CBF4_3926#,
              "checksums: CRC-32 of ""123456789""");
      Expect (Checksums.Adler_Update (Checksums.Adler_Initial, Text) = 16#091E_01DE#,
              "checksums: Adler-32 of ""123456789""");
      declare
         Zeros : constant Byte_Array (1 .. 100_000) := [others => 255];
      begin
         Expect (Checksums.Adler_Update (Checksums.Adler_Initial, Zeros)
                 = Checksums.Adler_Update (Checksums.Adler_Update (Checksums.Adler_Initial, Zeros (1 .. 37_000)),
                                           Zeros (37_001 .. 100_000)),
                 "checksums: Adler-32 in two pieces");
      end;
   end Test_Checksums;

   procedure Test_Zlib is
      Dir   : constant String := "tests/data/zlib/";
      Cases : File_Type;
      Count, Passed : Natural := 0;
   begin
      Open (Cases, In_File, Dir & "cases.txt");
      while not End_Of_File (Cases) loop
         declare
            use Ada.Strings.Fixed;
            Line   : constant String := Get_Line (Cases);
            S1     : constant Natural := Index (Line, " ");
            S2     : constant Natural := Index (Line, " ", S1 + 1);
            Name   : constant String := Line (Line'First .. S1 - 1);
            Want   : constant String := Line (S1 + 1 .. S2 - 1);
            Raw    : constant String := Line (S2 + 1 .. Line'Last);
            Data   : constant Bytes_Access := Read (Dir & Name & ".zz");
            Output : constant Bytes_Access := new Byte_Array (0 .. 600_000);
            Produced : Natural;
            Result : Status;
            Good   : Boolean;
         begin
            Inflate.Decompress (Data.all, Data'First, Data'Last, Inflate.Plain, Output.all, Produced, Result);
            if Want = "not_ok" then
               Good := Result /= Ok;
            elsif Want = "ok" then
               declare
                  Expected : constant Bytes_Access := Read (Dir & Raw & ".raw");
               begin
                  Good := Result = Ok and then Output (0 .. Produced - 1) = Expected.all;
               end;
            else
               Good := Image (Result) = Want;
            end if;
            Count := Count + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "zlib: " & Name & " gave " & Image (Result) & ", wanted " & Want);
         end;
      end loop;
      Close (Cases);
      Put_Line ("zlib streams passed:" & Passed'Image & " of" & Count'Image);
   end Test_Zlib;

   procedure Test_PNG is
      Dir   : constant String := "tests/data/pngsuite/";
      List  : File_Type;
      Count, Passed : Natural := 0;
   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line    : constant String := Get_Line (List);
            S1      : constant Natural := Index (Line, " ");
            Name    : constant String := Line (Line'First .. S1 - 1);
            Refused : constant Boolean := Line (S1 + 1 .. Line'Last) = "refused";
            Data    : constant Bytes_Access := Read (Dir & Name & ".png");
            H       : PNG.Header;
            Result  : Status;
            Good    : Boolean;
         begin
            PNG.Read_Header (Data.all, H, Result);
            if Result = Ok then
               declare
                  Scratch : constant Bytes_Access := new Byte_Array (0 .. PNG.Scratch_Size (H) - 1);
                  Image   : constant Bytes_Access := new Byte_Array (0 .. PNG.Image_Size (H) - 1);
               begin
                  PNG.Decode (Data.all, Scratch.all, Image.all, H, Result);
                  if Refused then
                     Good := Result /= Ok;
                  else
                     Good := Result = Ok and then Image.all = Read (Dir & Name & ".rgba").all;
                  end if;
               end;
            else
               Good := Refused;
            end if;
            Count := Count + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "png: " & Name & " gave " & Image (Result) & (if Refused then ", wanted a refusal" else ""));
         end;
      end loop;
      Close (List);
      Put_Line ("PngSuite images passed:" & Passed'Image & " of" & Count'Image);
   end Test_PNG;

   procedure Test_Hostile is
      use type Checksums.Word;
      Dir   : constant String := "tests/data/pngsuite/";
      List  : File_Type;
      Seed  : Checksums.Word := 2_463_534_242;
      Tried, Refused : Natural := 0;

      function Random (Below : Positive) return Natural is   --  xorshift32
         use Interfaces;
      begin
         Seed := Seed xor Shift_Left (Seed, 13);
         Seed := Seed xor Shift_Right (Seed, 17);
         Seed := Seed xor Shift_Left (Seed, 5);
         return Natural (Seed mod Checksums.Word (Below));
      end Random;

      --  Make each chunk's CRC match its (damaged) type and data.
      procedure Fix_CRCs (D : in out Byte_Array) is
         use Interfaces;
         Pos : Natural := 8;
         Len : Unsigned_32;
         C   : Checksums.Word;
      begin
         while Pos + 11 <= D'Last loop
            Len := Shift_Left (Unsigned_32 (D (Pos)), 24) or Shift_Left (Unsigned_32 (D (Pos + 1)), 16)
                   or Shift_Left (Unsigned_32 (D (Pos + 2)), 8) or Unsigned_32 (D (Pos + 3));
            exit when Len > Unsigned_32 (D'Last - Pos - 11);
            C := Checksums.CRC_Final
                   (Checksums.CRC_Update (Checksums.CRC_Initial, D (Pos + 4 .. Pos + 7 + Natural (Len))));
            for K in 0 .. 3 loop
               D (Pos + 8 + Natural (Len) + K) := Byte (Shift_Right (C, 8 * (3 - K)) and 16#FF#);
            end loop;
            Pos := Pos + 12 + Natural (Len);
         end loop;
      end Fix_CRCs;
   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line : constant String := Get_Line (List);
            Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
            Good : constant Bytes_Access := Read (Dir & Name & ".png");
         begin
            for Variant in 1 .. 60 loop
               declare
                  Cut  : constant Natural :=
                    (if Variant mod 7 = 0 then Random (Good'Length) else Good'Length);
                  D    : constant Bytes_Access := new Byte_Array'(Good (0 .. Cut - 1));
                  H    : PNG.Header;
                  Result : Status;
               begin
                  if D'Length > 0 then
                     for K in 1 .. 1 + Random (6) loop
                        declare
                           At_Byte : constant Natural :=
                             (if Random (4) = 0 then Random (D'Length)
                              else Natural'Min (D'Last, 33 + Random (D'Length)));
                        begin
                           D (At_Byte) :=
                             (if Random (2) = 0 then D (At_Byte) xor 2**Random (8) else Byte (Random (256)));
                        end;
                     end loop;
                     Fix_CRCs (D.all);
                  end if;
                  PNG.Read_Header (D.all, H, Result);
                  if Result = Ok then
                     declare
                        Scratch : constant Bytes_Access := new Byte_Array (0 .. PNG.Scratch_Size (H) - 1);
                        Image   : constant Bytes_Access := new Byte_Array (0 .. PNG.Image_Size (H) - 1);
                     begin
                        PNG.Decode (D.all, Scratch.all, Image.all, H, Result);
                     end;
                  end if;
                  Tried := Tried + 1;
                  if Result /= Ok then
                     Refused := Refused + 1;
                  end if;
               exception
                  when E : others =>
                     Expect (False, "hostile: " & Name & " variant" & Variant'Image & " raised "
                             & Ada.Exceptions.Exception_Information (E));
               end;
            end loop;
         end;
      end loop;
      Close (List);
      Put_Line ("hostile files read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile;

   type Coefficients_Access is access JPEG.Coefficient_Array;

   --  Decode a JPEG with buffers its header asks for.
   procedure Decode_JPEG (Data : Byte_Array; H : out JPEG.Header; Result : out Status; Pixels : out Bytes_Access) is
   begin
      Pixels := null;
      JPEG.Read_Header (Data, H, Result);
      if Result = Ok then
         declare
            Coefs  : constant Coefficients_Access := new JPEG.Coefficient_Array (0 .. JPEG.Coefficient_Count (H) - 1);
            Planes : constant Bytes_Access := new Byte_Array (0 .. JPEG.Plane_Size (H) - 1);
         begin
            Pixels := new Byte_Array (0 .. JPEG.Image_Size (H) - 1);
            JPEG.Decode (Data, Coefs.all, Planes.all, Pixels.all, H, Result);
         end;
      end if;
   end Decode_JPEG;

   procedure Test_JPEG is
      use type Checksums.Word;
      Dir   : constant String := "tests/data/jpeg/";
      List  : File_Type;
      Count, Passed : Natural := 0;
   begin
      Open (List, In_File, Dir & "cases.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line   : constant String := Get_Line (List);
            S1     : constant Natural := Index (Line, " ");
            Name   : constant String := Line (Line'First .. S1 - 1);
            Rest   : constant String := Line (S1 + 1 .. Line'Last);
            Data   : constant Bytes_Access := Read (Dir & Name & ".jpg");
            H      : JPEG.Header;
            Result : Status;
            Pixels : Bytes_Access;
            Good   : Boolean;
            Got    : Checksums.Word := 0;
         begin
            Decode_JPEG (Data.all, H, Result, Pixels);
            if Result = Ok then
               Got := Checksums.CRC_Final (Checksums.CRC_Update (Checksums.CRC_Initial, Pixels.all));
            end if;
            if Rest'Length > 3 and then Rest (Rest'First .. Rest'First + 2) = "ok " then
               declare
                  Want : constant String := Rest (Rest'First + 3 .. Rest'Last);
                  Hex  : constant String := Want (Index (Want, " ", Going => Ada.Strings.Backward) + 1 .. Want'Last);
                  Size : constant String := Want (Want'First .. Index (Want, " ", Going => Ada.Strings.Backward) - 1);
               begin
                  Good := Result = Ok
                    and then Trim (H.Width'Image, Ada.Strings.Left) & " "
                             & Trim (H.Height'Image, Ada.Strings.Left) = Size
                    and then Got = Checksums.Word'Value ("16#" & Hex & "#");
               end;
            else
               Good := Image (Result) = Rest;
            end if;
            Count := Count + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "jpeg: " & Name & " gave " & Image (Result) & ", wanted " & Rest);
         end;
      end loop;
      Close (List);
      Put_Line ("JPEG files passed:" & Passed'Image & " of" & Count'Image);
   end Test_JPEG;

   --  TIFF, read from memory through Read_At.
   type Memory is record
      Data : Bytes_Access;
   end record;

   procedure Read_At (S : in out Memory; Offset : Long_Long_Integer; Into : out Byte_Array; Got : out Natural) is
   begin
      Got := 0;
      Into := [others => 0];
      if Offset < 0 or else Offset > Long_Long_Integer (S.Data'Last) then
         return;
      end if;
      Got := Natural'Min (Into'Length, S.Data'Last - Natural (Offset) + 1);
      Into (Into'First .. Into'First + Got - 1) := S.Data (Natural (Offset) .. Natural (Offset) + Got - 1);
   end Read_At;

   package Memory_TIFF is new Pictura.TIFF (Memory, Read_At);

   --  The region (X, Y, W, H) of page P at depth D, or a failure.
   procedure Decode_TIFF
     (S : in out Memory; P : Memory_TIFF.Page; X, Y, W, H : Natural; D : Memory_TIFF.Depth;
      Pixels : out Bytes_Access; Result : out Status)
   is
      Compressed_Size, Block_Size : Natural;
      Limit : constant := 64 * 2**20;   --  what this test will allocate for one buffer
   begin
      Pixels := null;
      Memory_TIFF.Buffer_Sizes (S, P, X, Y, W, H, Compressed_Size, Block_Size, Result);
      if Result /= Ok then
         return;
      elsif Compressed_Size > Limit or else Block_Size > Limit
        or else Long_Long_Integer (W) * Long_Long_Integer (H) * 8 > Limit
      then
         Result := Too_Large;
         return;
      end if;
      declare
         Compressed : Bytes_Access := new Byte_Array (0 .. Compressed_Size - 1);
         Block      : Bytes_Access := new Byte_Array (0 .. Block_Size - 1);
      begin
         Pixels := new Byte_Array (0 .. W * H * Memory_TIFF.Pixel_Bytes (D) - 1);
         Memory_TIFF.Decode_Region (S, P, X, Y, W, H, D, Compressed.all, Block.all, Pixels.all, Result);
         Free (Compressed);
         Free (Block);
      end;
   end Decode_TIFF;

   procedure Test_TIFF is
      use type Checksums.Word;
      use Ada.Strings.Fixed;
      Dir   : constant String := "tests/data/tiff/";
      List  : File_Type;
      Count, Passed : Natural := 0;
   begin
      Open (List, In_File, Dir & "cases.txt");
      while not End_Of_File (List) loop
         declare
            Line   : constant String := Get_Line (List);
            --  The line's words.
            type Bounds is array (1 .. 10) of Natural;
            Firsts, Lasts : Bounds := [others => 0];
            N      : Natural := 0;
            At_Char : Natural := Line'First;
         begin
            while At_Char <= Line'Last and then N < 10 loop
               declare
                  Space : Natural := Index (Line (At_Char .. Line'Last), " ");
               begin
                  if Space = 0 then
                     Space := Line'Last + 1;
                  end if;
                  N := N + 1;
                  Firsts (N) := At_Char;
                  Lasts (N) := Space - 1;
                  At_Char := Space + 1;
               end;
            end loop;
            declare
               function Word (K : Positive) return String is (Line (Firsts (K) .. Lasts (K)));
               Name   : constant String := Word (1);
               S      : Memory := (Data => Read (Dir & Name & ".tif"));
               P      : Memory_TIFF.Page;
               Result : Status;
               Good   : Boolean := True;
               Why    : Ada.Strings.Unbounded.Unbounded_String;
            begin
               if Word (2) = "ok" then
                  Memory_TIFF.Read_Page (S, Natural'Value (Word (5)), P, Result);
                  Good := Result = Ok and then P.Width = Natural'Value (Word (3))
                    and then P.Height = Natural'Value (Word (4));
                  if not Good then
                     Why := Ada.Strings.Unbounded.To_Unbounded_String ("page: " & Image (Result));
                  end if;
                  for K in 0 .. 3 loop
                     exit when not Good;
                     declare
                        D : constant Memory_TIFF.Depth :=
                          (if K mod 2 = 0 then Memory_TIFF.Eight else Memory_TIFF.Sixteen);
                        Whole  : constant Boolean := K < 2;
                        Pixels : Bytes_Access;
                        Got    : Checksums.Word;
                     begin
                        if Whole then
                           Decode_TIFF (S, P, 0, 0, P.Width, P.Height, D, Pixels, Result);
                        else
                           Decode_TIFF (S, P, 5, 3, 40, 30, D, Pixels, Result);
                        end if;
                        if Result = Ok then
                           Got := Checksums.CRC_Final (Checksums.CRC_Update (Checksums.CRC_Initial, Pixels.all));
                           Good := Got = Checksums.Word'Value ("16#" & Word (6 + K) & "#");
                        else
                           Good := False;
                        end if;
                        if not Good then
                           Why := Ada.Strings.Unbounded.To_Unbounded_String
                             ((if Whole then "whole" else "region") & (if K mod 2 = 0 then " 8: " else " 16: ")
                              & Image (Result));
                        end if;
                     end;
                  end loop;
               else
                  Memory_TIFF.Read_Page (S, 0, P, Result);
                  Good := Image (Result) = Word (2);
                  Why := Ada.Strings.Unbounded.To_Unbounded_String (Image (Result));
               end if;
               Count := Count + 1;
               if Good then
                  Passed := Passed + 1;
               end if;
               Expect (Good, "tiff: " & Name & ": " & Ada.Strings.Unbounded.To_String (Why));
            end;
         end;
      end loop;
      Close (List);
      Put_Line ("TIFF files passed:" & Passed'Image & " of" & Count'Image);
   end Test_TIFF;

   --  Each TIFF case damaged at random, mostly where its header and
   --  directories are: never an exception.
   procedure Test_Hostile_TIFF is
      use type Checksums.Word;
      Dir   : constant String := "tests/data/tiff/";
      List  : File_Type;
      Seed  : Checksums.Word := 2_463_534_242;
      Tried, Refused : Natural := 0;

      function Random (Below : Positive) return Natural is
         use Interfaces;
      begin
         Seed := Seed xor Shift_Left (Seed, 13);
         Seed := Seed xor Shift_Right (Seed, 17);
         Seed := Seed xor Shift_Left (Seed, 5);
         return Natural (Seed mod Checksums.Word (Below));
      end Random;
   begin
      Open (List, In_File, Dir & "cases.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line : constant String := Get_Line (List);
            Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
            Good : constant Bytes_Access := Read (Dir & Name & ".tif");
         begin
            for Variant in 1 .. 40 loop
               declare
                  Cut : constant Natural := (if Variant mod 9 = 0 then Random (Good'Length) else Good'Length);
                  S   : Memory := (Data => new Byte_Array'(Good (0 .. Cut - 1)));
                  P   : Memory_TIFF.Page;
                  Pages  : Natural;
                  Result : Status;
                  Pixels : Bytes_Access;
               begin
                  if S.Data'Length > 0 then
                     for K in 1 .. 1 + Random (6) loop
                        declare
                           Len : constant Natural := S.Data'Length;
                           At_Byte : constant Natural :=
                             (case Random (3) is
                                 when 0 => Random (Len),
                                 when 1 => Random (Natural'Min (Len, 256)),
                                 when others => Len - 1 - Random (Natural'Min (Len, 600)));
                        begin
                           S.Data (At_Byte) :=
                             (case Random (4) is
                                 when 0 => S.Data (At_Byte) xor 2**Random (8),
                                 when 1 => Byte (Random (256)),
                                 when 2 => 0,
                                 when others => 16#FF#);
                        end;
                     end loop;
                  end if;
                  Memory_TIFF.Count_Pages (S, Pages, Result);
                  Memory_TIFF.Read_Page (S, 0, P, Result);
                  if Result = Ok then
                     Decode_TIFF (S, P, 0, 0, P.Width, P.Height,
                                  (if Variant mod 2 = 0 then Memory_TIFF.Eight else Memory_TIFF.Sixteen),
                                  Pixels, Result);
                  end if;
                  Tried := Tried + 1;
                  if Result /= Ok then
                     Refused := Refused + 1;
                  end if;
                  Free (Pixels);
                  Free (S.Data);
               exception
                  when E : others =>
                     Expect (False, "hostile tiff: " & Name & " variant" & Variant'Image & " raised "
                             & Ada.Exceptions.Exception_Information (E));
               end;
            end loop;
         end;
      end loop;
      Close (List);
      Put_Line ("hostile TIFF files read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_TIFF;

   --  Each JPEG case damaged at random (JPEG has no checksums, so all of it
   --  reaches the decoder): never an exception.
   procedure Decode_GIF (Data : Byte_Array; H : out GIF.Header; Result : out Status; Pixels : out Bytes_Access) is
   begin
      Pixels := null;
      GIF.Read_Header (Data, H, Result);
      if Result = Ok then
         Pixels := new Byte_Array (0 .. GIF.Image_Size (H) - 1);
         GIF.Decode (Data, Pixels.all, H, Result);
      end if;
   end Decode_GIF;

   procedure Test_GIF is
      Dir   : constant String := "tests/data/gif/";
      List  : File_Type;
      Count, Passed : Natural := 0;
   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line    : constant String := Get_Line (List);
            S1      : constant Natural := Index (Line, " ");
            Name    : constant String := Line (Line'First .. S1 - 1);
            Refused : constant Boolean := Line (S1 + 1 .. Line'Last) = "refused";
            Data    : constant Bytes_Access := Read (Dir & Name & ".gif");
            H       : GIF.Header;
            Result  : Status;
            Pixels  : Bytes_Access;
            Good    : Boolean;
         begin
            Decode_GIF (Data.all, H, Result, Pixels);
            if Refused then
               Good := Result /= Ok;
            else
               Good := Result = Ok and then Pixels.all = Read (Dir & Name & ".rgba").all;
            end if;
            Count := Count + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "gif: " & Name & " gave " & Image (Result) & (if Refused then ", wanted a refusal" else ""));
         end;
      end loop;
      Close (List);
      Put_Line ("GIF files passed:" & Passed'Image & " of" & Count'Image);
   end Test_GIF;

   procedure Test_Hostile_GIF is
      use type Checksums.Word;
      Dir   : constant String := "tests/data/gif/";
      List  : File_Type;
      Seed  : Checksums.Word := 2_463_534_242;
      Tried, Refused : Natural := 0;

      function Random (Below : Positive) return Natural is
         use Interfaces;
      begin
         Seed := Seed xor Shift_Left (Seed, 13);
         Seed := Seed xor Shift_Right (Seed, 17);
         Seed := Seed xor Shift_Left (Seed, 5);
         return Natural (Seed mod Checksums.Word (Below));
      end Random;
   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line : constant String := Get_Line (List);
            Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
            Good : constant Bytes_Access := Read (Dir & Name & ".gif");
         begin
            for Variant in 1 .. 60 loop
               declare
                  Cut : constant Natural := (if Variant mod 7 = 0 then Random (Good'Length) else Good'Length);
                  D   : constant Bytes_Access := new Byte_Array'(Good (0 .. Cut - 1));
                  H   : GIF.Header;
                  Result : Status;
                  Pixels : Bytes_Access;
               begin
                  if D'Length > 0 then
                     for K in 1 .. 1 + Random (8) loop
                        declare
                           At_Byte : constant Natural := Random (D'Length);
                        begin
                           D (At_Byte) :=
                             (case Random (3) is
                                 when 0 => D (At_Byte) xor 2**Random (8),
                                 when 1 => Byte (Random (256)),
                                 when others => 16#FF#);
                        end;
                     end loop;
                  end if;
                  Decode_GIF (D.all, H, Result, Pixels);
                  Tried := Tried + 1;
                  if Result /= Ok then
                     Refused := Refused + 1;
                  end if;
               exception
                  when E : others =>
                     Expect (False, "hostile gif: " & Name & " variant" & Variant'Image & " raised "
                             & Ada.Exceptions.Exception_Information (E));
               end;
            end loop;
         end;
      end loop;
      Close (List);
      Put_Line ("hostile GIF files read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_GIF;

   procedure Test_Hostile_JPEG is
      use type Checksums.Word;
      Dir   : constant String := "tests/data/jpeg/";
      List  : File_Type;
      Seed  : Checksums.Word := 88_675_123;
      Tried, Refused : Natural := 0;

      function Random (Below : Positive) return Natural is
         use Interfaces;
      begin
         Seed := Seed xor Shift_Left (Seed, 13);
         Seed := Seed xor Shift_Right (Seed, 17);
         Seed := Seed xor Shift_Left (Seed, 5);
         return Natural (Seed mod Checksums.Word (Below));
      end Random;
   begin
      Open (List, In_File, Dir & "cases.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line : constant String := Get_Line (List);
            Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
            Good : constant Bytes_Access := Read (Dir & Name & ".jpg");
         begin
            for Variant in 1 .. 80 loop
               declare
                  Cut : constant Natural := (if Variant mod 9 = 0 then Random (Good'Length) else Good'Length);
                  D   : constant Bytes_Access := new Byte_Array'(Good (0 .. Cut - 1));
                  H   : JPEG.Header;
                  Result : Status;
                  Pixels : Bytes_Access;
               begin
                  if D'Length > 0 then
                     for K in 1 .. 1 + Random (8) loop
                        declare
                           At_Byte : constant Natural := Random (D'Length);
                        begin
                           D (At_Byte) :=
                             (case Random (3) is
                                 when 0 => D (At_Byte) xor 2**Random (8),
                                 when 1 => Byte (Random (256)),
                                 when others => 16#FF#);
                        end;
                     end loop;
                  end if;
                  Decode_JPEG (D.all, H, Result, Pixels);
                  Tried := Tried + 1;
                  if Result /= Ok then
                     Refused := Refused + 1;
                  end if;
               exception
                  when E : others =>
                     Expect (False, "hostile jpeg: " & Name & " variant" & Variant'Image & " raised "
                             & Ada.Exceptions.Exception_Information (E));
               end;
            end loop;
         end;
      end loop;
      Close (List);
      Put_Line ("hostile JPEG files read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_JPEG;

begin
   Test_Checksums;
   Test_Zlib;
   Test_PNG;
   Test_JPEG;
   Test_TIFF;
   Test_GIF;
   Test_Hostile;
   Test_Hostile_JPEG;
   Test_Hostile_TIFF;
   Test_Hostile_GIF;
   New_Line;
   if Failures = 0 then
      Put_Line ("all passed");
   else
      Put_Line (Natural'Image (Failures) & " failed");
      Ada.Command_Line.Set_Exit_Status (1);
   end if;
end Test_Pictura;
