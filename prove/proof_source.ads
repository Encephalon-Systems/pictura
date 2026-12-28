--  A byte source the prover knows nothing about but Read_At's contract:
--  Pictura.TIFF proved over it is proved over every source.
with Pictura; use Pictura;

package Proof_Source with SPARK_Mode is

   type Source is limited private;

   procedure Read_At (S : in out Source; Offset : Long_Long_Integer; Into : out Byte_Array; Got : out Natural)
   with Post => Got <= Into'Length;

private
   pragma SPARK_Mode (Off);
   type Source is limited record
      Reads : Natural := 0;
   end record;
end Proof_Source;
