#include "gui/software.h"
#include <limits.h>

static uint32_t blend(uint32_t bg, uint32_t fg, unsigned alpha)
{
    const unsigned inverse = 255 - alpha;
    uint32_t result = 0;
    for (int shift = 0; shift <= 16; shift += 8) {
        unsigned value = ((bg >> shift) & 255) * inverse + ((fg >> shift) & 255) * alpha;
        result |= ((value + 127) / 255) << shift;
    }
    return result;
}

bool termole_render(uint32_t *pixels, int width, int height, const termole_font *font,
                    const termole_frame *frame, bool focused)
{
    if (!pixels || !frame || !frame->cells || !font || !font->glyph ||
        width <= 0 || height <= 0 || font->width <= 0 || font->height <= 0 ||
        font->width > INT_MAX / 65536 || font->height > INT_MAX / 65536 ||
        (size_t)width > SIZE_MAX / sizeof(*pixels) / height) return false;
    const int cw = font->width, ch = font->height;
    for (size_t i = 0; i < (size_t)width * height; ++i) pixels[i] = font->background;
    for (int row = 0; row < frame->rows && row * ch < height; ++row) {
        for (int col = 0; col < frame->columns && col * cw < width; ++col) {
            const termole_cell *cell = frame->cells + (size_t)row * frame->columns + col;
            if (cell->continuation) continue;
            unsigned attrs = cell->attributes;
            uint32_t fg = cell->foreground_is_default ? font->foreground : cell->foreground;
            uint32_t bg = cell->background_is_default ? font->background : cell->background;
            if (attrs & TERMOLE_CELL_INVERSE) {
                uint32_t swap = bg;
                bg = fg;
                fg = swap;
            }
            if (cell->selected) bg = 0x264f78;
            if (attrs & TERMOLE_CELL_FAINT) fg = blend(bg, fg, 128);
            bool visible = !(attrs & TERMOLE_CELL_INVISIBLE);
            const uint32_t *mask = visible && cell->codepoint_count &&
                cell->codepoint_count <= TERMOLE_CELL_MAX_CODEPOINTS &&
                !(cell->codepoint_count == 1 && cell->codepoints[0] == ' ')
                ? font->glyph(font->context, cell) : NULL;
            bool cursor = focused && frame->cursor_visible && row == frame->cursor_row &&
                          col == frame->cursor_column;
            int span = cell->width == 2 && col + 1 < frame->columns ? cw * 2 : cw;
            if (!cursor && !mask && !attrs && bg == font->background) continue;
            for (int y = 0; y < ch && row * ch + y < height; ++y) {
                uint32_t *dst = pixels + (size_t)(row * ch + y) * width + col * cw;
                bool line = visible && (((attrs & TERMOLE_CELL_UNDERLINE) && y == ch * 84 / 100)
                    || ((attrs & TERMOLE_CELL_STRIKETHROUGH) && y == ch / 2));
                for (int x = 0; x < span && col * cw + x < width; ++x) {
                    unsigned alpha = mask ? mask[(size_t)y * cw * 2 + x] & 255 : 0;
                    bool edge = cursor && (x == 0 || y == 0 || x == span-1 || y == ch-1);
                    dst[x] = edge || line ? fg : alpha ? blend(bg, fg, alpha) : bg;
                }
            }
        }
    }
    return true;
}
