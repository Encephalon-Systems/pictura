package body Proof_Source with SPARK_Mode => Off is

   procedure Read_At (S : in out Source; Offset : Long_Long_Integer; Into : out Byte_Array; Got : out Natural) is
      pragma Unreferenced (Offset);
   begin
      S.Reads := S.Reads + 1;
      Into := [others => 0];
      Got := 0;
   end Read_At;

end Proof_Source;
