#include "gui/gdi_render.h"
#include "gui/software.h"

#include <stdlib.h>
#include <string.h>

struct termole_gdi_renderer {
    HDC scratch;
    HBITMAP bitmap;
    HGDIOBJ previous;
    uint32_t *mask;
    HFONT normal;
    HFONT bold;
    HFONT italic;
    HFONT bold_italic;
    float cell_width;
    float cell_height;
    uint32_t default_foreground;
    uint32_t default_background;
};

static HFONT make_font(const wchar_t* family, int size, int weight, BOOL italic)
{
    return CreateFontW(-size, 0, 0, 0, weight, italic, FALSE, FALSE, DEFAULT_CHARSET,
                       OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
                       FIXED_PITCH | FF_MODERN, family);
}

termole_gdi_renderer* termole_gdi_create(const wchar_t* font_family, int font_size, int theme)
{
    if (font_size < 6) font_size = 6;
    if (font_size > 96) font_size = 96;
    const wchar_t* family = (font_family && *font_family) ? font_family : L"Consolas";

    termole_gdi_renderer* renderer = calloc(1, sizeof(*renderer));
    if (!renderer) return NULL;

    renderer->normal = make_font(family, font_size, FW_NORMAL, FALSE);
    renderer->bold = make_font(family, font_size, FW_BOLD, FALSE);
    renderer->italic = make_font(family, font_size, FW_NORMAL, TRUE);
    renderer->bold_italic = make_font(family, font_size, FW_BOLD, TRUE);
    if (!renderer->normal || !renderer->bold || !renderer->italic || !renderer->bold_italic) {
        termole_gdi_destroy(renderer);
        return NULL;
    }

    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) {
        termole_gdi_destroy(renderer);
        return NULL;
    }
    HGDIOBJ previous = SelectObject(dc, renderer->normal);
    TEXTMETRICW metrics;
    GetTextMetricsW(dc, &metrics);
    SIZE extent = { 0, 0 };
    GetTextExtentPoint32W(dc, L"M", 1, &extent);
    renderer->cell_width = (float)(extent.cx > 0 ? extent.cx : metrics.tmAveCharWidth);
    renderer->cell_height = (float)(metrics.tmHeight + metrics.tmExternalLeading);
    SelectObject(dc, previous);
    DeleteDC(dc);

    if (renderer->cell_width <= 0.0f || renderer->cell_height <= 0.0f) {
        termole_gdi_destroy(renderer);
        return NULL;
    }

    if (theme == 1) {
        renderer->default_foreground = 0x001E1E1Eu;
        renderer->default_background = 0x00FAFAFAu;
    } else {
        renderer->default_foreground = 0x00CCCCCCu;
        renderer->default_background = 0x000C0C0Cu;
    }
    renderer->scratch = CreateCompatibleDC(NULL);
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = 2 * (int)renderer->cell_width;
    info.bmiHeader.biHeight = -(int)renderer->cell_height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    renderer->bitmap = CreateDIBSection(NULL, &info, DIB_RGB_COLORS,
                                        (void **)&renderer->mask, NULL, 0);
    if (!renderer->scratch || !renderer->bitmap) {
        termole_gdi_destroy(renderer);
        return NULL;
    }
    renderer->previous = SelectObject(renderer->scratch, renderer->bitmap);
    SetTextColor(renderer->scratch, RGB(255,255,255));
    SetBkColor(renderer->scratch, 0);
    return renderer;
}

void termole_gdi_colors(termole_gdi_renderer *renderer, uint32_t fg, uint32_t bg)
{
    if (fg <= 0xffffff) renderer->default_foreground = fg;
    if (bg <= 0xffffff) renderer->default_background = bg;
}

void termole_gdi_destroy(termole_gdi_renderer* renderer)
{
    if (!renderer) return;
    if (renderer->normal) DeleteObject(renderer->normal);
    if (renderer->bold) DeleteObject(renderer->bold);
    if (renderer->italic) DeleteObject(renderer->italic);
    if (renderer->bold_italic) DeleteObject(renderer->bold_italic);
    if (renderer->previous) SelectObject(renderer->scratch, renderer->previous);
    if (renderer->bitmap) DeleteObject(renderer->bitmap);
    if (renderer->scratch) DeleteDC(renderer->scratch);
    free(renderer);
}

float termole_gdi_cell_width(const termole_gdi_renderer* renderer)
{
    return renderer ? renderer->cell_width : 0.0f;
}

float termole_gdi_cell_height(const termole_gdi_renderer* renderer)
{
    return renderer ? renderer->cell_height : 0.0f;
}

static void append_codepoint(WCHAR* out, int* length, uint32_t codepoint)
{
    if (codepoint > 0x10FFFF) codepoint = 0xFFFD;
    if (codepoint >= 0x10000) {
        codepoint -= 0x10000;
        out[(*length)++] = (WCHAR)(0xD800 + (codepoint >> 10));
        out[(*length)++] = (WCHAR)(0xDC00 + (codepoint & 0x3FF));
    } else {
        out[(*length)++] = (WCHAR)codepoint;
    }
}


static const uint32_t *glyph(void *context, const termole_cell *cell)
{
    termole_gdi_renderer *renderer = context;
    WCHAR text[TERMOLE_CELL_MAX_CODEPOINTS * 2];
    int length = 0;
    for (uint8_t i = 0; i < cell->codepoint_count; ++i)
        append_codepoint(text, &length, cell->codepoints[i]);
    bool bold = cell->attributes & TERMOLE_CELL_BOLD;
    bool italic = cell->attributes & TERMOLE_CELL_ITALIC;
    HFONT font = bold ? (italic ? renderer->bold_italic : renderer->bold)
                      : (italic ? renderer->italic : renderer->normal);
    HDC dc = renderer->scratch;
    HGDIOBJ previous = SelectObject(dc, font);
    RECT rect = {0, 0, 2 * (int)renderer->cell_width, (int)renderer->cell_height};
    BOOL ok = ExtTextOutW(dc, 0, 0, ETO_OPAQUE, &rect, text, length, NULL);
    SelectObject(dc, previous);
    GdiFlush();
    return ok ? renderer->mask : NULL;
}

void termole_gdi_paint(termole_gdi_renderer *r, HDC dc, const termole_frame *frame, int focused)
{
    if (!r || !dc || !frame) return;
    termole_font font = {(int)r->cell_width, (int)r->cell_height,
                         r->default_foreground, r->default_background, r, glyph};
    int width = frame->columns * font.width, height = frame->rows * font.height;
    if (!width || !height || (size_t)width > SIZE_MAX / sizeof(uint32_t) / height) return;
    uint32_t *pixels = malloc((size_t)width * height * sizeof(*pixels));
    if (termole_render(pixels, width, height, &font, frame, focused)) {
        BITMAPINFO info = {0};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = width;
        info.bmiHeader.biHeight = -height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        SetDIBitsToDevice(dc, 0, 0, width, height, 0, 0, 0, height, pixels, &info, DIB_RGB_COLORS);
    }
    free(pixels);
}
