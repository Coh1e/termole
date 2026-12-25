#include "gui/software.h"
#include <stdio.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed: %s\n", #test); return 1; } } while (0)

static const uint32_t *mask(void *ctx, const termole_cell *cell)
{
    (void)ctx;
    (void)cell;
    static const uint32_t dots[16] = {255, 128, 0, 255};
    return dots;
}

int main(void)
{
    termole_font font = {2, 4, 0xffffff, 0, NULL, mask};
    termole_cell cells[3] = {
        {.codepoints = {'A'}, .codepoint_count = 1, .width = 2, .foreground = 0xff0000},
        {.continuation = 1},
        {.codepoints = {'B'}, .codepoint_count = 1, .width = 1, .foreground = 0x123456,
         .attributes = TERMOLE_CELL_INVERSE | TERMOLE_CELL_INVISIBLE}
    };
    termole_frame frame = {.columns = 3, .rows = 1, .cells = cells};
    uint32_t pixels[26] = {0};
    pixels[20] = 0xcafe;
    CHECK(termole_render(pixels, 5, 4, &font, &frame, false));
    CHECK(pixels[0] == 0xff0000 && pixels[1] == 0x800000 && pixels[2] == 0);
    CHECK(pixels[3] == 0xff0000 && pixels[4] == 0x123456);
    CHECK(pixels[19] == 0x123456 && pixels[20] == 0xcafe);
    cells[0].selected = 1;
    cells[0].attributes = TERMOLE_CELL_UNDERLINE;
    CHECK(termole_render(pixels, 6, 4, &font, &frame, true));
    CHECK(pixels[6] == 0x264f78 && pixels[18] == 0xff0000);
    frame.cursor_visible = 1;
    CHECK(termole_render(pixels, 6, 4, &font, &frame, true));
    CHECK(pixels[6] == 0xff0000 && pixels[7] == 0x264f78);
    return 0;
}
