--  One pixel drawn over another, neither premultiplied, as libwebp's
--  animation decoder and Chromium compute it (their integer approximation of
--  Porter and Duff's "over"): an animated WebP's blended frames and an APNG's
--  APNG_BLEND_OP_OVER. A source alpha of 255 replaces the pixel and one of 0
--  leaves it, exactly.
private package Pictura.Blending with SPARK_Mode, Pure is

   --  The pixel at Image (At_Byte .. At_Byte + 3), red, green, blue, alpha,
   --  with (R, G, B, A) drawn over it.
   procedure Over (Image : in out Byte_Array; At_Byte : Natural; R, G, B, A : Byte)
   with Pre => At_Byte >= Image'First and then Image'Last < Natural'Last
               and then Long_Long_Integer (At_Byte) + 3 <= Long_Long_Integer (Image'Last);

end Pictura.Blending;
