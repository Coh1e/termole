#include "core/unicode.h"
#include "core/utf8_encode.h"
#include <termole/tui.h>
#include <stdio.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s\n", __LINE__, #expr); return 1; } } while (0)

int main(void)
{
    const char stream[] = "A\0\xe4\xb8\xad\xf0\x9f\x98\x80\xc0\x80\xed\xa0\x80"
                          "\xf4\x90\x80\x80\xe2\x82" "B\x80";
    const uint32_t expected[] = {'A', 0, 0x4e2d, 0x1f600, 0xfffd, 0xfffd, 0xfffd, 0xfffd, 'B', 0xfffd};
    for (size_t split = 0; split < sizeof stream; ++split) {
        termole_utf8_decoder state = {0};
        const char *p = stream;
        size_t count = 0;
        for (int part = 0; part < 2; ++part) {
            size_t n = part ? sizeof stream - 1 - split : split;
            uint32_t cp;
            while (termole_utf8_next(&state, &p, &n, &cp)) {
                CHECK(count < sizeof expected / sizeof *expected);
                CHECK(cp == expected[count++]);
            }
            CHECK(!n);
        }
        CHECK(!state.remaining && count == sizeof expected / sizeof *expected);
    }
    for (uint32_t cp = 0; cp <= 0x10ffff; ++cp) {
        if (cp >= 0xd800 && cp <= 0xdfff) continue;
        char bytes[4];
        const char *p = bytes;
        size_t n = termole_utf8_encode(cp, bytes);
        termole_utf8_decoder state = {0};
        uint32_t decoded;
        CHECK(termole_utf8_next(&state, &p, &n, &decoded));
        CHECK(!n && decoded == cp);
    }
    const char text[] = "a\xcc\x81\xe4\xb8\xad\t\xf0\x9f\x98\x80";
    CHECK(termole_text_width(text, sizeof text - 1) == 5);
    return 0;
}
