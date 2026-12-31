/* Write a four-component JPEG (CMYK or YCCK, with Adobe's marker) from a
 * binary PPM, through libjpeg, for tools/make_jpeg_gap_cases.py.
 *
 *   cc -O2 -o cmyk_jpeg tools/cmyk_jpeg.c -ljpeg
 *   cmyk_jpeg IN.ppm OUT.jpg cmyk|ycck H1xV1,H2xV2,H3xV3,H4xV4 baseline|progressive [arithmetic]
 *
 * Each pixel becomes C = 255 - R, M = 255 - G, Y = 255 - B, then K, the
 * least of the three, is taken out of them; libjpeg stores them inverted,
 * as Adobe does (Photoshop's convention, which every reader assumes). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <jpeglib.h>

static void fail(const char *why) { fprintf(stderr, "cmyk_jpeg: %s\n", why); exit(1); }

int main(int argc, char **argv) {
    if (argc < 6) fail("usage: IN.ppm OUT.jpg cmyk|ycck H1xV1,... baseline|progressive [arithmetic]");
    FILE *in = fopen(argv[1], "rb");
    if (!in) fail("cannot open the PPM");
    int w, h, max;
    if (fscanf(in, "P6 %d %d %d", &w, &h, &max) != 3 || max != 255) fail("not an 8-bit P6");
    fgetc(in);
    unsigned char *rgb = malloc((size_t)w * h * 3), *row = malloc((size_t)w * 4);
    if (fread(rgb, 3, (size_t)w * h, in) != (size_t)w * h) fail("short PPM");
    fclose(in);

    struct jpeg_compress_struct c;
    struct jpeg_error_mgr err;
    c.err = jpeg_std_error(&err);
    jpeg_create_compress(&c);
    FILE *out = fopen(argv[2], "wb");
    if (!out) fail("cannot write the JPEG");
    jpeg_stdio_dest(&c, out);
    c.image_width = w;
    c.image_height = h;
    c.input_components = 4;
    c.in_color_space = JCS_CMYK;
    jpeg_set_defaults(&c);
    jpeg_set_colorspace(&c, strcmp(argv[3], "ycck") == 0 ? JCS_YCCK : JCS_CMYK);
    int f[8];
    if (sscanf(argv[4], "%dx%d,%dx%d,%dx%d,%dx%d", &f[0], &f[1], &f[2], &f[3], &f[4], &f[5], &f[6], &f[7]) != 8)
        fail("four sampling factors, HxV each");
    for (int k = 0; k < 4; k++) {
        c.comp_info[k].h_samp_factor = f[2 * k];
        c.comp_info[k].v_samp_factor = f[2 * k + 1];
    }
    jpeg_set_quality(&c, 85, TRUE);
    if (strcmp(argv[5], "progressive") == 0) jpeg_simple_progression(&c);
    if (argc > 6 && strcmp(argv[6], "arithmetic") == 0) c.arith_code = TRUE;
    jpeg_start_compress(&c, TRUE);
    while (c.next_scanline < c.image_height) {
        const unsigned char *p = rgb + (size_t)c.next_scanline * w * 3;
        for (int x = 0; x < w; x++) {
            int cc = 255 - p[3 * x], m = 255 - p[3 * x + 1], y = 255 - p[3 * x + 2];
            int k = cc < m ? (cc < y ? cc : y) : (m < y ? m : y);
            /* Adobe's polarity: 255 is no ink. */
            row[4 * x] = 255 - (cc - k);
            row[4 * x + 1] = 255 - (m - k);
            row[4 * x + 2] = 255 - (y - k);
            row[4 * x + 3] = 255 - k;
        }
        JSAMPROW r = row;
        jpeg_write_scanlines(&c, &r, 1);
    }
    jpeg_finish_compress(&c);
    jpeg_destroy_compress(&c);
    fclose(out);
    return 0;
}
