#include <termole/core.h>
#include "core/utf8_encode.h"

termole_core_status termole_cell_text(const termole_cell* cell, char* buffer, size_t capacity,
                                      size_t* out_len)
{
    if (!cell || cell->codepoint_count > TERMOLE_CELL_MAX_CODEPOINTS) return TERMOLE_CORE_INVALID_ARGUMENT;
    size_t required = 0;
    char bytes[4];
    for (uint8_t index = 0; index < cell->codepoint_count; ++index) {
        required += termole_utf8_encode(cell->codepoints[index], bytes);
    }
    if (out_len) *out_len = required;
    if (!buffer || capacity < required + 1) return TERMOLE_CORE_OUT_OF_SPACE;
    size_t offset = 0;
    for (uint8_t index = 0; index < cell->codepoint_count; ++index) {
        offset += termole_utf8_encode(cell->codepoints[index], buffer + offset);
    }
    buffer[offset] = '\0';
    return TERMOLE_CORE_OK;
}
