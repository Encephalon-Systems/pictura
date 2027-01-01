with Pictura.Lab_Gamma;
with Pictura.Lab_Step;

package body Pictura.Lab with SPARK_Mode is

   --  V, held to Lo .. Hi. Every step below is held to a range it cannot
   --  leave, which changes nothing, so that each product is bounded.
   function Held (V, Lo, Hi : Float) return Float is (if V < Lo then Lo elsif V > Hi then Hi else V)
   with Pre => Lo <= Hi, Post => Held'Result in Lo .. Hi and then (if V in Lo .. Hi then Held'Result = V);

   --  L* as a percentage.
   function Percent (L : Natural) return Float is (Held (Float (L) * 100.0 / 65_535.0, 0.0, 100.0))
   with Pre => L <= 65_535, Post => Percent'Result in 0.0 .. 100.0;

   --  Y and the cube root of Y / 100 (cby), from L*.
   procedure Luminance (Lf : Float; Y, Cby : out Float)
   with Pre  => Lf in 0.0 .. 100.0,
        Post => Y in 0.0 .. 103.2 and then Cby in 0.0 .. 1.01
   is
   begin
      if Lf < 8.856 then
         Y := Held ((Lf * 100.0) / 903.292, 0.0, 1.0);
         Cby := Held (7.787 * (Y / 100.0) + 16.0 / 116.0, 0.0, 1.01);
      else
         Cby := Held ((Lf + 16.0) / 116.0, 0.0, 1.01);
         Y := Held (Held (Held (100.0 * Cby, 0.0, 101.0) * Cby, 0.0, 102.1) * Cby, 0.0, 103.2);
      end if;
   end Luminance;

   --  t for X (from a*, over 500) or Z (from b*, over 200).
   function T_Of_A (A : Integer; Cby : Float) return Float is
     (Held (Float (A) / 256.0 / 500.0 + Cby, -2.0, 2.0))
   with Pre => A in -32_768 .. 32_767 and then Cby in 0.0 .. 1.01, Post => T_Of_A'Result in -2.0 .. 2.0;

   function T_Of_B (B : Integer; Cby : Float) return Float is
     (Held (Cby - Float (B) / 256.0 / 200.0, -2.0, 2.0))
   with Pre => B in -32_768 .. 32_767 and then Cby in 0.0 .. 1.01, Post => T_Of_B'Result in -2.0 .. 2.0;

   --  Xn * f(t): linear below 0.2069, else Xn * t * t * t, a step at a time in
   --  libtiff's order.
   function Scaled (W : White_Value; T : Float) return Float
   with Pre => T in -2.0 .. 2.0, Post => Scaled'Result in -8.0E6 .. 8.0E6
   is
   begin
      if T < 0.2069 then
         return Held (W * (T - 0.13793), -3.0E6, 3.0E6) / 7.787;
      else
         return Held (Held (Held (W * T, -2.0E6, 2.0E6) * T, -4.0E6, 4.0E6) * T, -8.0E6, 8.0E6);
      end if;
   end Scaled;

   --  TIFFXYZToRGB's matrix, row K.
   function Row (K : Natural; X, Y, Z : Float) return Float
   with Pre => K <= 2 and then X in -8.0E6 .. 8.0E6 and then Y in 0.0 .. 103.2 and then Z in -8.0E6 .. 8.0E6
   is
   begin
      case K is
         when 0 => return 3.2410 * X + (-1.5374) * Y + (-0.4986) * Z;
         when 1 => return (-0.9692) * X + 1.8760 * Y + 0.0416 * Z;
         when others => return 0.0556 * X + (-0.2040) * Y + 1.0570 * Z;
      end case;
   end Row;

   --  A luminance through display_sRGB's table.
   function Level_Of (Lum : Float) return Level is (Lab_Gamma.Table (Lab_Step.Index (Lum)));

   function To_RGB (X0, Z0 : White_Value; L : Natural; A, B : Integer) return RGB is
      Y, Cby : Float;
   begin
      Luminance (Percent (L), Y, Cby);
      declare
         X : constant Float := Scaled (X0, T_Of_A (A, Cby));
         Z : constant Float := Scaled (Z0, T_Of_B (B, Cby));
      begin
         return [Level_Of (Row (0, X, Y, Z)), Level_Of (Row (1, X, Y, Z)), Level_Of (Row (2, X, Y, Z))];
      end;
   end To_RGB;

end Pictura.Lab;
