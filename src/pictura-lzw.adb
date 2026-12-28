package body Pictura.LZW with SPARK_Mode is

   Clear_Code : constant := 256;
   End_Code   : constant := 257;
   Table_Size : constant := 4096;

   subtype Code is Natural range 0 .. Table_Size - 1;

   type Code_Links is array (Code) of Code;
   type Code_Bytes is array (Code) of Byte;
   type Code_Lengths is array (Code) of Natural range 0 .. Table_Size;

   procedure Decompress
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   is
      --  Each entry is its prefix entry and one more byte.
      Prefix : Code_Links := [others => 0];
      Last   : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
      First  : Code_Bytes := [for I in Code => (if I < 256 then Byte (I) else 0)];
      Length : Code_Lengths := [for I in Code => (if I < 256 then 1 else 0)];

      Next_Free : Natural := 258;
      Width     : Natural := 9;
      Old       : Integer := -1;   --  the code before, -1 after a Clear

      Pos       : Natural := (if Input'Length = 0 then 0 else Input'First);
      Cur       : Byte := 0;       --  the byte being read, its next bit highest
      Bits_Left : Natural := 0;    --  in Cur
      Next      : Natural := Output'First;

      --  The code a width needs before the table outgrows it (early change).
      type Width_Limits is array (9 .. 12) of Natural;
      Limit : constant Width_Limits := [512, 1024, 2048, 4096];

      --  Write entry C at Next (as much as fits).
      procedure Emit (C : Code) with
        Pre  => Output'Last < Natural'Last and then Next >= Output'First and then Next <= Output'Last + 1
                and then Length (C) >= 1,
        Post => Next >= Output'First and then Next <= Output'Last + 1
      is
         L    : constant Natural := Length (C);
         Room : constant Natural := Output'Last + 1 - Next;
         E    : Code := C;
      begin
         --  The entry's bytes are found last first: walk back from its end.
         for K in reverse 0 .. L - 1 loop
            if K < Room then
               Output (Next + K) := Last (E);
            end if;
            E := Prefix (E);
         end loop;
         Next := Next + Natural'Min (L, Room);
      end Emit;
   begin
      Produced := 0;
      Result := Ok;
      while Next <= Output'Last loop
         pragma Loop_Invariant (Next >= Output'First and then Next <= Output'Last + 1);
         pragma Loop_Invariant (Width in 9 .. 12 and then Bits_Left <= 8);
         pragma Loop_Invariant (Input'Length = 0 or else Pos >= Input'First);
         pragma Loop_Invariant (Next_Free in 258 .. Table_Size);
         pragma Loop_Invariant (Old in -1 .. Next_Free - 1);
         pragma Loop_Invariant (for all K in Code => Length (K) <= Table_Size);
         pragma Loop_Invariant (for all K in 0 .. 255 => Length (K) = 1);
         declare
            C : Natural := 0;   --  the next code, Width bits, high first
         begin
            --  At most 12 bits, one at a time (a loop the prover unrolls).
            for B in 1 .. 12 loop
               exit when B > Width;
               if Bits_Left = 0 then
                  if Input'Length = 0 or else Pos > Input'Last then
                     Produced := Next - Output'First;
                     Result := Ok;   --  the data ends: what was decoded stands
                     return;
                  end if;
                  Cur := Input (Pos);
                  Bits_Left := 8;
                  if Pos < Input'Last then
                     Pos := Pos + 1;
                  else
                     Pos := Input'Last + 1;
                  end if;
               end if;
               C := C * 2 + (if Cur >= 128 then 1 else 0);
               Cur := Cur * 2;
               Bits_Left := Bits_Left - 1;
            end loop;

            if C = End_Code then
               exit;
            elsif C = Clear_Code then
               Next_Free := 258;
               Width := 9;
               Old := -1;
            elsif Old < 0 then
               if C > 255 then
                  Result := Malformed;
                  exit;
               end if;
               Emit (C);
               Old := C;
            elsif C > Next_Free or else C >= Table_Size then
               Result := Malformed;
               exit;
            else
               if Next_Free < Table_Size then
                  --  The new entry: the old one and the first byte of this
                  --  one (or, for the code being defined, of the old one).
                  declare
                     Head : constant Byte := (if C < Next_Free then First (C) else First (Old));
                  begin
                     if Length (Old) >= Table_Size - 1 then
                        Result := Malformed;
                        exit;
                     end if;
                     Prefix (Next_Free) := Old;
                     Last (Next_Free) := Head;
                     First (Next_Free) := First (Old);
                     Length (Next_Free) := Length (Old) + 1;
                     Next_Free := Next_Free + 1;
                  end;
                  --  Early change: one code before the table needs the width.
                  if Width < 12 and then Next_Free + 1 >= Limit (Width) then
                     Width := Width + 1;
                  end if;
               elsif C = Next_Free then
                  Result := Malformed;   --  a code past a full table
                  exit;
               end if;
               if C < Table_Size and then Length (C) >= 1 then
                  Emit (C);
               else
                  Result := Malformed;
                  exit;
               end if;
               Old := C;
            end if;
         end;
      end loop;
      Produced := Next - Output'First;
   end Decompress;

   procedure Unpack_Bits
     (Input    : Byte_Array;
      Output   : in out Byte_Array;
      Produced : out Natural;
      Result   : out Status)
   is
      Pos  : Natural := (if Input'Length = 0 then 0 else Input'First);
      Next : Natural := Output'First;
   begin
      Result := Ok;
      while Input'Length > 0 and then Pos <= Input'Last and then Next <= Output'Last loop
         pragma Loop_Invariant (Next >= Output'First and then Next <= Output'Last + 1 and then Pos >= Input'First);
         pragma Loop_Variant (Increases => Pos);
         declare
            N : constant Natural := Natural (Input (Pos));
         begin
            if N < 128 then   --  N + 1 bytes as they are
               if N + 1 > Input'Last - Pos then
                  Result := Truncated;
                  exit;
               end if;
               for K in 1 .. Natural'Min (N + 1, Output'Last + 1 - Next) loop
                  pragma Loop_Invariant (Next = Next'Loop_Entry + K - 1);
                  Output (Next) := Input (Pos + K);
                  Next := Next + 1;
               end loop;
               Pos := Pos + N + 2;
            elsif N > 128 then   --  the next byte, 257 - N times
               if Pos = Input'Last then
                  Result := Truncated;
                  exit;
               end if;
               for K in 1 .. Natural'Min (257 - N, Output'Last + 1 - Next) loop
                  pragma Loop_Invariant (Next = Next'Loop_Entry + K - 1);
                  Output (Next) := Input (Pos + 1);
                  Next := Next + 1;
               end loop;
               Pos := Pos + 2;
            else
               Pos := Pos + 1;   --  128: nothing
            end if;
         end;
      end loop;
      Produced := Next - Output'First;
   end Unpack_Bits;

end Pictura.LZW;
