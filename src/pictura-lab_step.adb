package body Pictura.Lab_Step with SPARK_Mode is

   function Held (V, Lo, Hi : Float) return Float is (if V < Lo then Lo elsif V > Hi then Hi else V)
   with Pre => Lo <= Hi, Post => Held'Result in Lo .. Hi and then (if V in Lo .. Hi then Held'Result = V);

   function Index (Lum : Float) return Natural is
      Step : constant Float := 99.0 / 1500.0;
      V    : constant Float := Held (Lum, 1.0, 100.0);
      Q    : constant Float := Held ((V - 1.0) / Step, 0.0, 1600.0);
      --  The largest I with I <= Q, found by halving: only comparisons with
      --  whole numbers, which floats hold exactly.
      Lo : Natural := 0;
      Hi : Natural := Steps;
   begin
      if Q >= 1500.0 then
         return Steps;
      end if;
      pragma Assert (Float (Lo) <= Q and then Q < Float (Hi));
      while Hi - Lo > 1 loop
         pragma Loop_Invariant (Lo < Hi and then Hi <= Steps);
         pragma Loop_Invariant (Float (Lo) <= Q and then Q < Float (Hi));
         pragma Loop_Variant (Decreases => Hi - Lo);
         declare
            Mid : constant Natural := Lo + (Hi - Lo) / 2;
         begin
            if Float (Mid) <= Q then
               Lo := Mid;
            else
               Hi := Mid;
            end if;
         end;
      end loop;
      return Lo;
   end Index;

end Pictura.Lab_Step;
