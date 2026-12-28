--  Pictura.TIFF, instantiated for proof (gnatprove proves a generic
--  through its instances).
pragma SPARK_Mode;
with Pictura.TIFF;
with Proof_Source;

package Proof_TIFF is new Pictura.TIFF (Proof_Source.Source, Proof_Source.Read_At);
