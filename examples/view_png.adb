--  view_png FILE ...: each picture (PNG, JPEG or TIFF), decoded by Pictura,
--  fitted to the window over a checkerboard (so transparency shows). Left
--  and Right move between them; Escape closes. --shot OUT.ppm saves the
--  first and stops; --rgba OUT writes the first's pixels and stops.
with Ada.Command_Line;  use Ada.Command_Line;
with Ada.Directories;
with Ada.Streams.Stream_IO;
with Ada.Text_IO;
with Fenestra.Geometry; use Fenestra.Geometry;
with Pictura;
with Pictura.PNG;
with Pictura.JPEG;
with Pictura.TIFF;
with Tabula;
with Tabula.Canvases;   use Tabula.Canvases;
with Tabula.Windows;    use Tabula.Windows;

procedure View_PNG is

   use type Pictura.Status;
   type Bytes_Access is access Pictura.Byte_Array;

   type Picture is record
      Width, Height : Natural := 0;
      Pixels        : Bytes_Access;     --  RGBA, from Pictura
      Result        : Pictura.Status := Pictura.Ok;
   end record;

   --  TIFF is read from the file itself, a piece at a time.
   type Disk is limited record
      File : Ada.Streams.Stream_IO.File_Type;
      Size : Long_Long_Integer := 0;
   end record;

   procedure Read_At (S : in out Disk; Offset : Long_Long_Integer; Into : out Pictura.Byte_Array; Got : out Natural) is
      package SIO renames Ada.Streams.Stream_IO;
   begin
      Into := [others => 0];
      Got := 0;
      if Offset < 0 or else Offset >= S.Size or else Into'Length = 0 then
         return;
      end if;
      Got := Natural (Long_Long_Integer'Min (Long_Long_Integer (Into'Length), S.Size - Offset));
      SIO.Set_Index (S.File, SIO.Positive_Count (Offset + 1));
      Pictura.Byte_Array'Read (SIO.Stream (S.File), Into (Into'First .. Into'First + Got - 1));
   end Read_At;

   package Disk_TIFF is new Pictura.TIFF (Disk, Read_At);

   function Load_TIFF (Path : String) return Picture is
      package SIO renames Ada.Streams.Stream_IO;
      S : Disk;
      H : Disk_TIFF.Page;
      P : Picture;
      Compressed_Size, Block_Size : Natural;
   begin
      SIO.Open (S.File, SIO.In_File, Path);
      S.Size := Long_Long_Integer (Ada.Directories.Size (Path));
      Disk_TIFF.Read_Page (S, 0, H, P.Result);
      if P.Result = Pictura.Ok then
         Disk_TIFF.Buffer_Sizes (S, H, 0, 0, H.Width, H.Height, Compressed_Size, Block_Size, P.Result);
      end if;
      if P.Result = Pictura.Ok then
         declare
            Compressed : constant Bytes_Access := new Pictura.Byte_Array (0 .. Compressed_Size - 1);
            Block      : constant Bytes_Access := new Pictura.Byte_Array (0 .. Block_Size - 1);
         begin
            P.Pixels := new Pictura.Byte_Array (0 .. H.Width * H.Height * 4 - 1);
            Disk_TIFF.Decode_Region (S, H, 0, 0, H.Width, H.Height, Disk_TIFF.Eight,
                                     Compressed.all, Block.all, P.Pixels.all, P.Result);
            P.Width := H.Width;
            P.Height := H.Height;
         end;
      end if;
      SIO.Close (S.File);
      return P;
   end Load_TIFF;

   function Load (Path : String) return Picture is
      use type Pictura.Byte;
      package SIO renames Ada.Streams.Stream_IO;
      F    : SIO.File_Type;
      Data : constant Bytes_Access := new Pictura.Byte_Array (0 .. Natural (Ada.Directories.Size (Path)) - 1);
      H    : Pictura.PNG.Header;
      P    : Picture;
   begin
      if Path'Length > 4 and then (Path (Path'Last - 3 .. Path'Last) = ".tif" or else
                                   (Path'Length > 5 and then Path (Path'Last - 4 .. Path'Last) = ".tiff"))
      then
         return Load_TIFF (Path);
      end if;
      SIO.Open (F, SIO.In_File, Path);
      Pictura.Byte_Array'Read (SIO.Stream (F), Data.all);
      SIO.Close (F);
      if Data'Length > 2 and then Data (0) = 16#FF# and then Data (1) = 16#D8# then
         declare
            JH : Pictura.JPEG.Header;
            type Coefficients_Access is access Pictura.JPEG.Coefficient_Array;
         begin
            Pictura.JPEG.Read_Header (Data.all, JH, P.Result);
            if P.Result = Pictura.Ok then
               declare
                  Coefs  : constant Coefficients_Access :=
                    new Pictura.JPEG.Coefficient_Array (0 .. Pictura.JPEG.Coefficient_Count (JH) - 1);
                  Planes : constant Bytes_Access := new Pictura.Byte_Array (0 .. Pictura.JPEG.Plane_Size (JH) - 1);
               begin
                  P.Pixels := new Pictura.Byte_Array (0 .. Pictura.JPEG.Image_Size (JH) - 1);
                  Pictura.JPEG.Decode (Data.all, Coefs.all, Planes.all, P.Pixels.all, JH, P.Result);
                  P.Width := JH.Width;
                  P.Height := JH.Height;
               end;
            end if;
         end;
         return P;
      end if;
      Pictura.PNG.Read_Header (Data.all, H, P.Result);
      if P.Result = Pictura.Ok then
         declare
            Scratch : Bytes_Access := new Pictura.Byte_Array (0 .. Pictura.PNG.Scratch_Size (H) - 1);
         begin
            P.Pixels := new Pictura.Byte_Array (0 .. Pictura.PNG.Image_Size (H) - 1);
            Pictura.PNG.Decode (Data.all, Scratch.all, P.Pixels.all, H, P.Result);
            P.Width := H.Width;
            P.Height := H.Height;
            pragma Unreferenced (Scratch);
         end;
      end if;
      return P;
   end Load;

   function Shot_At return Natural is
   begin
      for I in 1 .. Argument_Count - 1 loop
         if Argument (I) = "--shot" or else Argument (I) = "--rgba" then
            return I;
         end if;
      end loop;
      return 0;
   end Shot_At;

   Shot    : constant Natural := Shot_At;
   Count   : constant Natural := Argument_Count - (if Shot > 0 then 2 else 0);
   Current : Positive := 1;

   function Name (N : Positive) return String is
     (Argument (if Shot > 0 and then N >= Shot then N + 2 else N));

   procedure Draw (C : in out Canvas; P : Picture) is
      B      : constant Rect := Bounds (C);
      Margin : constant := 24;
      Room_W : constant Natural := Natural'Max (1, B.Width - 2 * Margin);
      Room_H : constant Natural := Natural'Max (1, B.Height - 2 * Margin);
   begin
      Clear (C, Tabula.Institutional.Ground);
      if P.Result /= Pictura.Ok or else P.Width = 0 then
         Fill (C, (B.Width / 2 - 60, B.Height / 2 - 4, 120, 8), Tabula.Institutional.Hot);
         return;
      end if;
      declare
         --  Fit, and enlarge small pictures by whole steps so pixels stay square.
         Fit_Scale : constant Float :=
           Float'Min (Float (Room_W) / Float (P.Width), Float (Room_H) / Float (P.Height));
         Scale  : constant Float := (if Fit_Scale >= 2.0 then Float'Floor (Fit_Scale) else Float'Min (1.0, Fit_Scale));
         W      : constant Natural := Natural'Max (1, Natural (Float (P.Width) * Scale));
         H      : constant Natural := Natural'Max (1, Natural (Float (P.Height) * Scale));
         X0     : constant Natural := (B.Width - W) / 2;
         Y0     : constant Natural := (B.Height - H) / 2;
      begin
         for Y in 0 .. H - 1 loop
            for X in 0 .. W - 1 loop
               declare
                  SX : constant Natural := Natural'Min (P.Width - 1, Natural (Float'Floor (Float (X) / Scale)));
                  SY : constant Natural := Natural'Min (P.Height - 1, Natural (Float'Floor (Float (Y) / Scale)));
                  I  : constant Natural := 4 * (SY * P.Width + SX);
                  Check : constant Tabula.Byte := (if (X / 12 + Y / 12) mod 2 = 0 then 200 else 150);
               begin
                  Blend (C, X0 + X, Y0 + Y, (Check, Check, Check), 255);
                  Blend (C, X0 + X, Y0 + Y,
                         (Tabula.Byte (P.Pixels (I)), Tabula.Byte (P.Pixels (I + 1)), Tabula.Byte (P.Pixels (I + 2))),
                         Tabula.Byte (P.Pixels (I + 3)));
               end;
            end loop;
         end loop;
         Frame (C, (X0 - 1, Y0 - 1, W + 2, H + 2), Tabula.Institutional.Line);
      end;
   end Draw;

   W     : Window;
   C     : Canvas;
   Shown : Picture;
   Leave : Boolean := False;
begin
   if Count = 0 then
      Ada.Text_IO.Put_Line ("usage: view_png FILE.png ... [--shot OUT.ppm]");
      return;
   end if;
   Shown := Load (Name (Current));
   if Shot > 0 and then Argument (Shot) = "--rgba" then
      declare
         package SIO renames Ada.Streams.Stream_IO;
         F : SIO.File_Type;
      begin
         SIO.Create (F, SIO.Out_File, Argument (Shot + 1));
         if Shown.Pixels /= null then
            Pictura.Byte_Array'Write (SIO.Stream (F), Shown.Pixels.all);
         end if;
         SIO.Close (F);
         Ada.Text_IO.Put_Line (Name (Current) & ": " & Shown.Result'Image & Shown.Width'Image & " x"
                               & Shown.Height'Image);
         return;
      end;
   end if;
   Open (W, "Pictura: a picture viewer", 1100, 760);
   Ada.Text_IO.Put_Line (Name (Current) & ": " & Shown.Result'Image & Shown.Width'Image & " x" & Shown.Height'Image);
   while not Leave loop
      Fit (W, C);
      Draw (C, Shown);
      Show (W, C);
      if Shot > 0 then
         Save (C, Argument (Shot + 1));
         return;
      end if;
      declare
         E : constant Event := Next (W, 60.0);
         Was : constant Positive := Current;
      begin
         case E.Kind is
            when Close => Leave := True;
            when Key_Press =>
               case E.Pressed is
                  when Escape => Leave := True;
                  when Right | Down | Page_Down => Current := (if Current = Count then 1 else Current + 1);
                  when Left | Up | Page_Up => Current := (if Current = 1 then Count else Current - 1);
                  when others => null;
               end case;
            when others => null;
         end case;
         if Current /= Was then
            Shown := Load (Name (Current));
            Ada.Text_IO.Put_Line (Name (Current) & ": " & Shown.Result'Image & Shown.Width'Image
                                  & " x" & Shown.Height'Image);
         end if;
      end;
   end loop;
end View_PNG;
