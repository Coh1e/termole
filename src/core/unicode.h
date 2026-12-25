#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t value, minimum;
    unsigned remaining;
} termole_utf8_decoder;

/* Zero-initialize once per stream. False means more input is needed.
 * Invalid sequences yield U+FFFD, leaving a new lead byte for the next call. */
bool termole_utf8_next(termole_utf8_decoder *state, const char **data, size_t *size, uint32_t *out);
int termole_codepoint_width(uint32_t codepoint);

#ifdef __cplusplus
}
#endif
