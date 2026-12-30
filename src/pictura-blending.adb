package body Pictura.Blending with SPARK_Mode is

   procedure Over (Image : in out Byte_Array; At_Byte : Natural; R, G, B, A : Byte) is
      SA : constant Natural := Natural (A);
   begin
      if SA = 255 then
         Image (At_Byte) := R;
         Image (At_Byte + 1) := G;
         Image (At_Byte + 2) := B;
         Image (At_Byte + 3) := A;
      elsif SA > 0 then
         declare
            DA    : constant Natural := Natural (Image (At_Byte + 3));
            --  What is left of the pixel below: DA * (255 - SA) / 255, nearly.
            DFA   : constant Natural := DA * (256 - SA) / 256;
            Both  : constant Positive := SA + DFA;
            Scale : constant Natural := 2**24 / Both;

            subtype LL is Long_Long_Integer;

            function Mix (S, D : Byte) return Byte is
              (Byte (LL'Min (255, (LL (S) * LL (SA) + LL (D) * LL (DFA)) * LL (Scale) / 2**24)));
         begin
            Image (At_Byte) := Mix (R, Image (At_Byte));
            Image (At_Byte + 1) := Mix (G, Image (At_Byte + 1));
            Image (At_Byte + 2) := Mix (B, Image (At_Byte + 2));
            Image (At_Byte + 3) := Byte (Natural'Min (Both, 255));
         end;
      end if;
   end Over;

end Pictura.Blending;
