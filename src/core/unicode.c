#include "core/unicode.h"
#include <termole/tui.h>
#include <limits.h>

bool termole_utf8_next(termole_utf8_decoder *state, const char **data, size_t *size, uint32_t *out)
{
    while (*size) {
        uint8_t byte = (uint8_t)**data;
        if (state->remaining && (byte & 0xc0) != 0x80) {
            *state = (termole_utf8_decoder){0};
            *out = 0xfffd;
            return true;
        }
        ++*data;
        --*size;
        if (state->remaining) {
            state->value = (state->value << 6) | (byte & 0x3f);
            if (--state->remaining) continue;
            uint32_t cp = state->value;
            bool invalid = cp < state->minimum || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff);
            *out = invalid ? 0xfffd : cp;
            *state = (termole_utf8_decoder){0};
            return true;
        }
        if ((byte & 0xe0) == 0xc0)
            *state = (termole_utf8_decoder){byte & 0x1f, 0x80, 1};
        else if ((byte & 0xf0) == 0xe0)
            *state = (termole_utf8_decoder){byte & 0x0f, 0x800, 2};
        else if ((byte & 0xf8) == 0xf0)
            *state = (termole_utf8_decoder){byte & 7, 0x10000, 3};
        else {
            *out = byte < 0x80 ? byte : 0xfffd;
            return true;
        }
    }
    return false;
}

static bool in_range(uint32_t codepoint, uint32_t low, uint32_t high)
{
    return codepoint >= low && codepoint <= high;
}

int termole_codepoint_width(uint32_t codepoint)
{
    if (codepoint == 0) return 0;
    if (codepoint < 0x20 || (codepoint >= 0x7F && codepoint < 0xA0)) return 0;
    if (codepoint == 0x200B || codepoint == 0x200C || codepoint == 0x200D ||
        in_range(codepoint, 0x200E, 0x200F) || in_range(codepoint, 0x202A, 0x202E) ||
        in_range(codepoint, 0x2060, 0x2064) || in_range(codepoint, 0x2066, 0x206F) ||
        codepoint == 0xFEFF || in_range(codepoint, 0xFE00, 0xFE0F) ||
        in_range(codepoint, 0xE0100, 0xE01EF) || in_range(codepoint, 0x1F3FB, 0x1F3FF)) {
        return 0;
    }
    if (in_range(codepoint, 0x0300, 0x036F) || in_range(codepoint, 0x1AB0, 0x1AFF) ||
        in_range(codepoint, 0x1DC0, 0x1DFF) || in_range(codepoint, 0x20D0, 0x20FF) ||
        in_range(codepoint, 0xFE20, 0xFE2F)) {
        return 0;
    }
    if (in_range(codepoint, 0x1100, 0x115F) || in_range(codepoint, 0x2329, 0x232A) ||
        in_range(codepoint, 0x2E80, 0x303E) || in_range(codepoint, 0x3041, 0x33FF) ||
        in_range(codepoint, 0x3400, 0x4DBF) || in_range(codepoint, 0x4E00, 0x9FFF) ||
        in_range(codepoint, 0xA000, 0xA4CF) || in_range(codepoint, 0xA960, 0xA97F) ||
        in_range(codepoint, 0xAC00, 0xD7A3) || in_range(codepoint, 0xF900, 0xFAFF) ||
        in_range(codepoint, 0xFE10, 0xFE19) || in_range(codepoint, 0xFE30, 0xFE6F) ||
        in_range(codepoint, 0xFF00, 0xFF60) || in_range(codepoint, 0xFFE0, 0xFFE6) ||
        in_range(codepoint, 0x1F000, 0x1FAFF) || in_range(codepoint, 0x20000, 0x3FFFD)) {
        return 2;
    }
    return 1;
}

int termole_text_width(const char *bytes, size_t size)
{
    termole_utf8_decoder decoder = {0};
    int width = 0;
    uint32_t cp;
    while (termole_utf8_next(&decoder, &bytes, &size, &cp)) {
        int cells = termole_codepoint_width(cp);
        if (width > INT_MAX - cells) return INT_MAX;
        width += cells;
    }
    return width;
}
