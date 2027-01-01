--  Which entry of display_sRGB's gamma table (Pictura.Lab_Gamma) a
--  luminance falls in, as libtiff's TIFFCIELabToRGBInit computes it. Apart
--  from the table, whose 1,501 values would crowd every proof that sees it.
package Pictura.Lab_Step with SPARK_Mode is

   Steps : constant := 1_500;

   --  The luminance held to 1 .. 100, then counted in steps of
   --  (100 - 1) / 1500 and truncated, as libtiff's (int) does.
   function Index (Lum : Float) return Natural
   with Post => Index'Result <= Steps;

end Pictura.Lab_Step;
