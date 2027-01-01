/* Prints libtiff's gamma table for CIE L*a*b* to sRGB, as its RGBA reader builds it, for
   src/pictura-lab_gamma.ads:  gcc -O2 tools/lab_gamma_table.c -ltiff -o /tmp/t && /tmp/t */
#include <stdio.h>
#include <tiffio.h>
/* libtiff's own sRGB display and gamma table for CIE L*a*b*, as its RGBA reader builds them. */
static const TIFFDisplay display_sRGB = {
    {{3.2410f, -1.5374f, -0.4986f}, {-0.9692f, 1.8760f, 0.0416f}, {0.0556f, -0.2040f, 1.0570f}},
    100.0f, 100.0f, 100.0f, 255, 255, 255, 1.0f, 1.0f, 1.0f, 2.4f, 2.4f, 2.4f};
int main(void) {
    static TIFFCIELabToRGB c;
    float white[3] = {96.4250f, 100.0f, 82.4680f};
    TIFFCIELabToRGBInit(&c, &display_sRGB, white);
    for (int i = 0; i <= c.range; i++) {
        float v = c.Yr2r[i], w = c.Yg2g[i], x = c.Yb2b[i];
        unsigned r = (unsigned)(v > 0 ? v + 0.5f : v - 0.5f);
        if (v != w || v != x) { printf("guns differ at %d\n", i); return 1; }
        printf("%u\n", r);
    }
    printf("step %.9g\n", c.rstep);
    static const float wp[] = {96.4250f / (96.4250f + 100.0f + 82.4680f), 100.0f / (96.4250f + 100.0f + 82.4680f)};
    printf("white %.9g %.9g\n", wp[0], wp[1]);
    return 0;
}
