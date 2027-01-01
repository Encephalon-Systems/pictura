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
--  GIF animation: every file of tests/data/gif_animation
--  (tools/make_gif_animation_cases.py) gives every frame ImageMagick's
--  -coalesce draws, with its delay, disposal and the loop count; and every
--  file of tests/data/gif gives as its first frame what Decode gives.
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
with Pictura.WebP;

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

   --  Every frame of a PNG file, as Play_GIF.
   procedure Play_PNG
     (Data    : Byte_Array;
      Frames  : out Bytes_Access;
      Count   : out Natural;
      Info    : out Ada.Strings.Unbounded.Unbounded_String;
      Loops   : out Natural;
      Result  : out Status)
   is
      use Ada.Strings.Unbounded;
      function Img (N : Natural) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Left));
      H      : PNG.Header;
      A      : PNG.Animation;
      Canvas, Saved, Own, Scratch : Bytes_Access;
      F      : PNG.Frame;
      Done   : Boolean;
      Max    : Natural := 64;
   begin
      Frames := null;
      Count := 0;
      Info := Null_Unbounded_String;
      Loops := 0;
      PNG.Read_Header (Data, H, Result);
      if Result /= Ok then
         return;
      end if;
      declare
         Size : constant Natural := PNG.Image_Size (H);
      begin
         if Size > 2**22 then
            Max := 1;
         end if;
         Canvas := new Byte_Array (0 .. Size - 1);
         Saved := new Byte_Array (0 .. Size - 1);
         Own := new Byte_Array (0 .. Size - 1);
         Scratch := new Byte_Array (0 .. PNG.Scratch_Size (H) - 1);
         Frames := new Byte_Array (0 .. Max * Size - 1);
         PNG.Start (Data, H, A, Canvas.all, Result);
         while Result = Ok loop
            PNG.Next_Frame (Data, H, A, Canvas.all, Saved.all, Own.all, Scratch.all, F, Done, Result);
            exit when Done or else Result /= Ok;
            if Count < Max then
               Frames (Count * Size .. (Count + 1) * Size - 1) := Canvas.all;
            end if;
            Count := Count + 1;
            Append (Info, Img (F.Left) & " " & Img (F.Top) & " " & Img (F.Width) & " " & Img (F.Height) & " "
                    & Img (F.Delay_Num) & " " & Img (F.Delay_Den) & " "
                    & Img (PNG.Disposal_Method'Pos (F.Disposal)) & " " & (if F.Blend then "1" else "0") & ASCII.LF);
         end loop;
         Loops := A.Loops;
      end;
      Free (Canvas);
      Free (Saved);
      Free (Own);
      Free (Scratch);
   end Play_PNG;

   procedure Test_APNG is
      use Ada.Strings.Unbounded;
      Dir   : constant String := "tests/data/apng/";
      List  : File_Type;
      Total, Passed, Same, Tried : Natural := 0;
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
            Frames  : Bytes_Access;
            Count, Loops : Natural;
            Info    : Unbounded_String;
            Result  : Status;
            Good    : Boolean;
         begin
            Play_PNG (Data.all, Frames, Count, Info, Loops, Result);
            if Refused then
               Good := Result /= Ok;
            else
               declare
                  Want   : constant Bytes_Access := Read (Dir & Name & ".frames");
                  Info_F : File_Type;
                  Wanted : Unbounded_String;
                  Want_Loops : Natural;
               begin
                  Open (Info_F, In_File, Dir & Name & ".info");
                  declare
                     L1 : constant String := Get_Line (Info_F);
                  begin
                     Want_Loops := Natural'Value (L1 (L1'First + 6 .. L1'Last));
                  end;
                  while not End_Of_File (Info_F) loop
                     Append (Wanted, Get_Line (Info_F) & ASCII.LF);
                  end loop;
                  Close (Info_F);
                  Good := Result = Ok and then Info = Wanted and then Loops = Want_Loops
                    and then Frames /= null and then Want'Length <= Frames'Length
                    and then Count > 0 and then Want'Length mod Count = 0
                    and then Frames (0 .. Want'Length - 1) = Want.all;
               end;
            end if;
            Total := Total + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "apng: " & Name & " gave " & Image (Result) & "," & Count'Image & " frames"
                    & (if Refused then ", wanted a refusal" else ""));
            Free (Frames);
         end;
      end loop;
      Close (List);

      --  Every still PngSuite image plays as one frame, the one Decode draws.
      Open (List, In_File, "tests/data/pngsuite/expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line : constant String := Get_Line (List);
            Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
            Data : constant Bytes_Access := Read ("tests/data/pngsuite/" & Name & ".png");
            H    : PNG.Header;
            R1, R2 : Status;
            Frames : Bytes_Access;
            Count, Loops : Natural;
            Info : Unbounded_String;
         begin
            PNG.Read_Header (Data.all, H, R1);
            if R1 = Ok then
               declare
                  Scratch : Bytes_Access := new Byte_Array (0 .. PNG.Scratch_Size (H) - 1);
                  Image   : Bytes_Access := new Byte_Array (0 .. PNG.Image_Size (H) - 1);
               begin
                  PNG.Decode (Data.all, Scratch.all, Image.all, H, R1);
                  if R1 = Ok then
                     Tried := Tried + 1;
                     Play_PNG (Data.all, Frames, Count, Info, Loops, R2);
                     if R2 = Ok and then Count = 1 and then Frames (0 .. Image'Length - 1) = Image.all then
                        Same := Same + 1;
                     else
                        Expect (False, "apng: " & Name & " does not play as the one frame Decode draws");
                     end if;
                     Free (Frames);
                  end if;
                  Free (Scratch);
                  Free (Image);
               end;
            end if;
         end;
      end loop;
      Close (List);
      Put_Line ("APNG files passed:" & Passed'Image & " of" & Total'Image & "; still PNGs as one frame:"
                & Same'Image & " of" & Tried'Image);
   end Test_APNG;

   procedure Test_Hostile (Dir : String) is
      use type Checksums.Word;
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
                        Scratch : Bytes_Access := new Byte_Array (0 .. PNG.Scratch_Size (H) - 1);
                        Image   : Bytes_Access := new Byte_Array (0 .. PNG.Image_Size (H) - 1);
                        Frames  : Bytes_Access;
                        Count, Loops : Natural;
                        Info    : Ada.Strings.Unbounded.Unbounded_String;
                        R       : Status;
                     begin
                        PNG.Decode (D.all, Scratch.all, Image.all, H, Result);
                        Free (Scratch);
                        Free (Image);
                        Play_PNG (D.all, Frames, Count, Info, Loops, R);
                        Free (Frames);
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
      Put_Line ("hostile " & Dir & " files read and played without an exception:" & Tried'Image & " ("
                & Refused'Image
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

   procedure Test_JPEG (Dir : String) is
      use type Checksums.Word;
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
      Put_Line ("JPEG files (" & Dir & ") passed:" & Passed'Image & " of" & Count'Image);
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
      Compressed_Size, Coefficient_Count, Block_Size : Natural;
      Limit : constant := 64 * 2**20;   --  what this test will allocate for one buffer
      type Coefficients_Access is access Pictura.JPEG.Coefficient_Array;
      procedure Free is new Ada.Unchecked_Deallocation (Pictura.JPEG.Coefficient_Array, Coefficients_Access);
   begin
      Pixels := null;
      --  The JPEG-aware pair, which reads every page.
      Memory_TIFF.Buffer_Sizes (S, P, X, Y, W, H, Compressed_Size, Coefficient_Count, Block_Size, Result);
      if Result /= Ok then
         return;
      elsif Compressed_Size > Limit or else Block_Size > Limit or else Coefficient_Count > Limit
        or else Long_Long_Integer (W) * Long_Long_Integer (H) * 8 > Limit
      then
         Result := Too_Large;
         return;
      end if;
      declare
         Compressed   : Bytes_Access := new Byte_Array (0 .. Compressed_Size - 1);
         Block        : Bytes_Access := new Byte_Array (0 .. Block_Size - 1);
         Coefficients : Coefficients_Access := new Pictura.JPEG.Coefficient_Array (0 .. Coefficient_Count - 1);
      begin
         Pixels := new Byte_Array (0 .. W * H * Memory_TIFF.Pixel_Bytes (D) - 1);
         Memory_TIFF.Decode_Region (S, P, X, Y, W, H, D, Compressed.all, Coefficients.all, Block.all, Pixels.all,
                                    Result);
         Free (Compressed);
         Free (Block);
         Free (Coefficients);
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

   --  Every frame of an animation, one after another in Frames, with
   --  each frame's delay and disposal. Stops at the first status not Ok.
   procedure Play_GIF
     (Data    : Byte_Array;
      Frames  : out Bytes_Access;
      Count   : out Natural;
      Info    : out Ada.Strings.Unbounded.Unbounded_String;
      Loops   : out Natural;
      Result  : out Status)
   is
      use Ada.Strings.Unbounded;
      H      : GIF.Header;
      A      : GIF.Animation;
      Canvas, Saved : Bytes_Access;
      F      : GIF.Frame;
      Done   : Boolean;
      Max    : Natural := 64;   --  the frames kept (all are played)
   begin
      Frames := null;
      Count := 0;
      Info := Null_Unbounded_String;
      Loops := 1;
      GIF.Read_Header (Data, H, Result);
      if Result /= Ok then
         return;
      end if;
      declare
         Size : constant Natural := GIF.Image_Size (H);
      begin
         if Size > 2**22 then
            Max := 1;   --  a large screen (a damaged header, mostly): only the first frame kept
         end if;
         Canvas := new Byte_Array (0 .. Size - 1);
         Saved := new Byte_Array (0 .. Size - 1);
         Frames := new Byte_Array (0 .. Max * Size - 1);
         GIF.Start (Data, H, A, Canvas.all, Saved.all, Result);
         while Result = Ok loop
            GIF.Next_Frame (Data, H, A, Canvas.all, Saved.all, F, Done, Result);
            exit when Done;
            if Count < Max then
               Frames (Count * Size .. (Count + 1) * Size - 1) := Canvas.all;
            end if;
            Count := Count + 1;
            Append (Info, Ada.Strings.Fixed.Trim (F.Delay_Time'Image, Ada.Strings.Left) & " "
                    & Ada.Strings.Fixed.Trim (GIF.Disposal_Method'Pos (F.Disposal)'Image, Ada.Strings.Left)
                    & ASCII.LF);
            exit when Count > 100_000;   --  a file is finite, but a damaged one need not end soon
         end loop;
         Loops := A.Loops;
      end;
      Free (Canvas);
      Free (Saved);
   end Play_GIF;

   procedure Test_GIF_Animation is
      use Ada.Strings.Unbounded;
      Dir   : constant String := "tests/data/gif_animation/";
      List  : File_Type;
      Total, Passed : Natural := 0;
   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            Name   : constant String := Get_Line (List);
            Data   : constant Bytes_Access := Read (Dir & Name & ".gif");
            Want   : constant Bytes_Access := Read (Dir & Name & ".frames");
            Info_F : File_Type;
            Wanted : Unbounded_String;
            Want_Loops : Natural := 0;
            Frames : Bytes_Access;
            Count  : Natural;
            Info   : Unbounded_String;
            Loops  : Natural;
            Result : Status;
            Good   : Boolean;
         begin
            Open (Info_F, In_File, Dir & Name & ".info");
            declare
               First : constant String := Get_Line (Info_F);
            begin
               Want_Loops := Natural'Value (First (First'First + 6 .. First'Last));
            end;
            while not End_Of_File (Info_F) loop
               Append (Wanted, Get_Line (Info_F) & ASCII.LF);
            end loop;
            Close (Info_F);
            Play_GIF (Data.all, Frames, Count, Info, Loops, Result);
            Good := Result = Ok and then Info = Wanted and then Loops = Want_Loops
              and then Count * (if Count = 0 then 1 else Want'Length / Count) = Want'Length
              and then Frames /= null and then Want'Length <= Frames'Length
              and then Frames (0 .. Want'Length - 1) = Want.all;
            Total := Total + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "gif animation: " & Name & " gave " & Image (Result) & "," & Count'Image & " frames, loops"
                    & Loops'Image & (if Info /= Wanted then ", other delays or disposals" else ""));
            Free (Frames);
         end;
      end loop;
      Close (List);

      --  Every still file: its first frame is what Decode draws.
      declare
         Still : constant String := "tests/data/gif/";
         Same  : Natural := 0;
         Tried : Natural := 0;
      begin
         Open (List, In_File, Still & "expected.txt");
         while not End_Of_File (List) loop
            declare
               use Ada.Strings.Fixed;
               Line : constant String := Get_Line (List);
               Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
               Data : constant Bytes_Access := Read (Still & Name & ".gif");
               H    : GIF.Header;
               R1, R2 : Status;
               Pixels, Frames : Bytes_Access;
               Count, Loops : Natural;
               Info : Unbounded_String;
            begin
               Decode_GIF (Data.all, H, R1, Pixels);
               if R1 = Ok then
                  Tried := Tried + 1;
                  Play_GIF (Data.all, Frames, Count, Info, Loops, R2);
                  if Count >= 1 and then Frames (0 .. Pixels'Length - 1) = Pixels.all then
                     Same := Same + 1;
                  else
                     Expect (False, "gif animation: " & Name & "'s first frame is not what Decode draws");
                  end if;
                  Free (Frames);
               end if;
            end;
         end loop;
         Close (List);
         Put_Line ("GIF animations passed:" & Passed'Image & " of" & Total'Image & "; first frames as Decode:"
                   & Same'Image & " of" & Tried'Image);
      end;
   end Test_GIF_Animation;

   type Pixels_Access is access WebP.Pixel_Array;
   type Codes_Access is access WebP.Code_Array;
   procedure Free is new Ada.Unchecked_Deallocation (WebP.Pixel_Array, Pixels_Access);
   WebP_Codes : constant Codes_Access := new WebP.Code_Array (0 .. WebP.Codes_Size - 1);

   procedure Decode_WebP (Data : Byte_Array; Result : out Status; Image : out Bytes_Access) is
      H      : WebP.Header;
      Pixels : Pixels_Access;
   begin
      Image := null;
      WebP.Read_Header (Data, H, Result);
      if Result = Ok then
         Image := new Byte_Array (0 .. WebP.Image_Size (H) - 1);
         Pixels := new WebP.Pixel_Array (0 .. WebP.Pixels_Size (H) - 1);
         WebP.Decode (Data, H, Image.all, Pixels.all, WebP_Codes.all, Result);
         Free (Pixels);
      end if;
   end Decode_WebP;

   procedure Test_WebP (Dir : String) is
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
            Data    : constant Bytes_Access := Read (Dir & Name & ".webp");
            Result  : Status;
            Pixels  : Bytes_Access;
            Good    : Boolean;
         begin
            Decode_WebP (Data.all, Result, Pixels);
            if Refused then
               Good := Result /= Ok;
            else
               Good := Result = Ok and then Pixels.all = Read (Dir & Name & ".rgba").all;
            end if;
            Count := Count + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "webp: " & Name & " gave " & Image (Result) & (if Refused then ", wanted a refusal" else ""));
            Free (Pixels);
         end;
      end loop;
      Close (List);
      Put_Line ("WebP files in " & Dir & " passed:" & Passed'Image & " of" & Count'Image);
   end Test_WebP;

   --  Every frame of a WebP file, as Play_GIF.
   procedure Play_WebP
     (Data    : Byte_Array;
      Frames  : out Bytes_Access;
      Count   : out Natural;
      Info    : out Ada.Strings.Unbounded.Unbounded_String;
      Loops   : out Natural;
      Result  : out Status)
   is
      use Ada.Strings.Unbounded;
      function Img (N : Natural) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Left));
      H      : WebP.Header;
      A      : WebP.Animation;
      Canvas, Scratch : Bytes_Access;
      Pixels : Pixels_Access;
      F      : WebP.Frame;
      Done   : Boolean;
      Max    : Natural := 64;
   begin
      Frames := null;
      Count := 0;
      Info := Null_Unbounded_String;
      Loops := 0;
      WebP.Read_Header (Data, H, Result);
      if Result /= Ok then
         return;
      end if;
      declare
         Size : constant Natural := WebP.Image_Size (H);
      begin
         if Size > 2**22 then
            Max := 1;
         end if;
         Canvas := new Byte_Array (0 .. Size - 1);
         Scratch := new Byte_Array (0 .. Size - 1);
         Pixels := new WebP.Pixel_Array (0 .. WebP.Pixels_Size (H) - 1);
         Frames := new Byte_Array (0 .. Max * Size - 1);
         WebP.Start (H, A, Canvas.all, Result);
         while Result = Ok loop
            WebP.Next_Frame (Data, H, A, Canvas.all, Scratch.all, Pixels.all, WebP_Codes.all, F, Done, Result);
            exit when Done or else Result /= Ok;
            if Count < Max then
               Frames (Count * Size .. (Count + 1) * Size - 1) := Canvas.all;
            end if;
            Count := Count + 1;
            Append (Info, Img (F.Left) & " " & Img (F.Top) & " " & Img (F.Width) & " " & Img (F.Height) & " "
                    & Img (F.Duration) & " " & (if F.Blend then "1" else "0") & " "
                    & (if WebP."=" (F.Disposal, WebP.Background) then "1" else "0") & ASCII.LF);
         end loop;
         Loops := A.Loops;
      end;
      Free (Canvas);
      Free (Scratch);
      Free (Pixels);
   end Play_WebP;

   procedure Test_WebP_Animation is
      use Ada.Strings.Unbounded;
      Dir   : constant String := "tests/data/webp_animation/";
      List  : File_Type;
      Total, Passed : Natural := 0;

      --  Every still file plays as one frame, the one Decode draws.
      procedure Check_Still (D : String) is
         Same, Tried : Natural := 0;
      begin
         Open (List, In_File, D & "expected.txt");
         while not End_Of_File (List) loop
            declare
               use Ada.Strings.Fixed;
               Line : constant String := Get_Line (List);
               Name : constant String := Line (Line'First .. Index (Line, " ") - 1);
               Data : constant Bytes_Access := Read (D & Name & ".webp");
               R1, R2 : Status;
               Pixels, Frames : Bytes_Access;
               Count, Loops : Natural;
               Info : Unbounded_String;
            begin
               Decode_WebP (Data.all, R1, Pixels);
               if R1 = Ok and then Name /= "animated" then
                  Tried := Tried + 1;
                  Play_WebP (Data.all, Frames, Count, Info, Loops, R2);
                  if R2 = Ok and then Count = 1 and then Frames (0 .. Pixels'Length - 1) = Pixels.all then
                     Same := Same + 1;
                  else
                     Expect (False, "webp animation: " & Name & " does not play as the one frame Decode draws");
                  end if;
                  Free (Frames);
               end if;
               Free (Pixels);
            end;
         end loop;
         Close (List);
         Total := Total + Tried;
         Passed := Passed + Same;
      end Check_Still;

   begin
      Open (List, In_File, Dir & "expected.txt");
      while not End_Of_File (List) loop
         declare
            use Ada.Strings.Fixed;
            Line    : constant String := Get_Line (List);
            S1      : constant Natural := Index (Line, " ");
            Name    : constant String := Line (Line'First .. S1 - 1);
            Refused : constant Boolean := Line (S1 + 1 .. Line'Last) = "refused";
            Data    : constant Bytes_Access := Read (Dir & Name & ".webp");
            Frames  : Bytes_Access;
            Count, Loops : Natural;
            Info    : Unbounded_String;
            Result  : Status;
            Good    : Boolean;
         begin
            Play_WebP (Data.all, Frames, Count, Info, Loops, Result);
            if Refused then
               Good := Result /= Ok;
            else
               declare
                  Want   : constant Bytes_Access := Read (Dir & Name & ".frames");
                  Info_F : File_Type;
                  Wanted : Unbounded_String;
                  Want_Loops : Natural;
                  First  : Bytes_Access;
                  R      : Status;
               begin
                  Open (Info_F, In_File, Dir & Name & ".info");
                  declare
                     L1 : constant String := Get_Line (Info_F);
                  begin
                     Want_Loops := Natural'Value (L1 (L1'First + 6 .. L1'Last));
                  end;
                  while not End_Of_File (Info_F) loop
                     Append (Wanted, Get_Line (Info_F) & ASCII.LF);
                  end loop;
                  Close (Info_F);
                  Good := Result = Ok and then Info = Wanted and then Loops = Want_Loops
                    and then Frames /= null and then Want'Length <= Frames'Length
                    and then Count > 0 and then Want'Length mod Count = 0
                    and then Frames (0 .. Want'Length - 1) = Want.all;
                  --  Decode draws the first frame.
                  Decode_WebP (Data.all, R, First);
                  Good := Good and then R = Ok and then First.all = Frames (0 .. First'Length - 1);
                  Free (First);
               end;
            end if;
            Total := Total + 1;
            if Good then
               Passed := Passed + 1;
            end if;
            Expect (Good, "webp animation: " & Name & " gave " & Image (Result) & "," & Count'Image & " frames"
                    & (if Refused then ", wanted a refusal" else ""));
            Free (Frames);
         end;
      end loop;
      Close (List);

      Check_Still ("tests/data/webp/");
      Check_Still ("tests/data/webp_lossy/");
      Put_Line ("WebP animations passed:" & Passed'Image & " of" & Total'Image & " (still files as one frame too)");
   end Test_WebP_Animation;

   procedure Test_Hostile_GIF (Dir : String) is
      use type Checksums.Word;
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
            Name : constant String :=
              (if Index (Line, " ") = 0 then Line else Line (Line'First .. Index (Line, " ") - 1));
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
                  declare
                     Frames : Bytes_Access;
                     Count, Loops : Natural;
                     Info   : Ada.Strings.Unbounded.Unbounded_String;
                     Played : Status;
                  begin
                     Play_GIF (D.all, Frames, Count, Info, Loops, Played);
                     Free (Frames);
                  end;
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
      Put_Line ("hostile " & Dir & " files read and played without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_GIF;

   procedure Test_Hostile_WebP (Dir : String) is
      use type Checksums.Word;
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
            Name : constant String :=
              (if Index (Line, " ") = 0 then Line else Line (Line'First .. Index (Line, " ") - 1));
            Good : constant Bytes_Access := Read (Dir & Name & ".webp");
         begin
            for Variant in 1 .. 60 loop
               declare
                  Cut : constant Natural := (if Variant mod 7 = 0 then Random (Good'Length) else Good'Length);
                  D   : constant Bytes_Access := new Byte_Array'(Good (0 .. Cut - 1));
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
                  Decode_WebP (D.all, Result, Pixels);
                  Free (Pixels);
                  declare
                     Frames : Bytes_Access;
                     Count, Loops : Natural;
                     Info   : Ada.Strings.Unbounded.Unbounded_String;
                     R      : Status;
                  begin
                     Play_WebP (D.all, Frames, Count, Info, Loops, R);
                     Free (Frames);
                  end;
                  Tried := Tried + 1;
                  if Result /= Ok then
                     Refused := Refused + 1;
                  end if;
               exception
                  when E : others =>
                     Expect (False, "hostile webp: " & Name & " variant" & Variant'Image & " raised "
                             & Ada.Exceptions.Exception_Information (E));
               end;
            end loop;
         end;
      end loop;
      Close (List);
      Put_Line ("hostile " & Dir & " files read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_WebP;

   procedure Test_Hostile_JPEG (Dir : String) is
      use type Checksums.Word;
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
      Put_Line ("hostile JPEG files (" & Dir & ") read without an exception:" & Tried'Image & " (" & Refused'Image
                & " refused, the rest decoded)");
   end Test_Hostile_JPEG;

begin
   Test_Checksums;
   Test_Zlib;
   Test_PNG;
   Test_JPEG ("tests/data/jpeg/");
   Test_JPEG ("tests/data/jpeg_gaps/");
   Test_TIFF;
   Test_GIF;
   Test_GIF_Animation;
   Test_WebP ("tests/data/webp/");
   Test_WebP ("tests/data/webp_lossy/");
   Test_WebP_Animation;
   Test_APNG;
   Test_Hostile ("tests/data/pngsuite/");
   Test_Hostile ("tests/data/apng/");
   Test_Hostile_JPEG ("tests/data/jpeg/");
   Test_Hostile_JPEG ("tests/data/jpeg_gaps/");
   Test_Hostile_TIFF;
   Test_Hostile_GIF ("tests/data/gif/");
   Test_Hostile_GIF ("tests/data/gif_animation/");
   Test_Hostile_WebP ("tests/data/webp/");
   Test_Hostile_WebP ("tests/data/webp_lossy/");
   Test_Hostile_WebP ("tests/data/webp_animation/");
   New_Line;
   if Failures = 0 then
      Put_Line ("all passed");
   else
      Put_Line (Natural'Image (Failures) & " failed");
      Ada.Command_Line.Set_Exit_Status (1);
   end if;
end Test_Pictura;
