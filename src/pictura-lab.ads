--  CIE L*a*b* to sRGB as libtiff's RGBA reader computes it: TIFFCIELab16ToXYZ,
--  then TIFFXYZToRGB with its display_sRGB, in single precision and in
--  libtiff's order of operations, so that the bytes are libtiff's.
--
--  A unit of its own so that each floating-point step is proved in a
--  small context (inside the TIFF generic the provers do not reach these).
package Pictura.Lab with SPARK_Mode is

   --  The reference white's X and Z, as Y is 100.
   subtype White_Value is Float range -1.0E6 .. 1.0E6;

   subtype Level is Natural range 0 .. 255;
   type RGB is array (0 .. 2) of Level;

   --  L* in 0 .. 65_535 (100 is 65_535), a* and b* in 256ths.
   function To_RGB (X0, Z0 : White_Value; L : Natural; A, B : Integer) return RGB
   with Pre => L <= 65_535 and then A in -32_768 .. 32_767 and then B in -32_768 .. 32_767;

end Pictura.Lab;
