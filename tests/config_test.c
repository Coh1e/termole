#include "config.h"
#include <string.h>
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "failed at line %d: %s\n", __LINE__, #expr); return 1; } } while (0)

int main(void)
{
    startup_config cfg = {0};
    CHECK(config_read_text("[main]\nshell='test-shell --example'\nfont='Mono, Fallback:size=15'\n"
                    "initial-color-theme='light'\n[colors-light]\nbackground='f0f0f0'\n"
                    "[colors-dark]\nbackground='000000'\n[cursor]\nblink=true", &cfg));
    CHECK(!strcmp(cfg.shell, "test-shell --example") && !strcmp(cfg.family, "Mono"));
    CHECK(cfg.pixels == 20 && cfg.background == 0xf0f0f0);
    CHECK(config_read_text("", &cfg));
    CHECK(cfg.columns == 80 && cfg.rows == 24 && !cfg.has_size);
    CHECK(config_read_text("[main]\ntitle='中文'\ninitial-window-size-chars='93x27'\n"
                    "font='Test Font:size=15'\n[colors]\nforeground='#abcdef'\nbackground='000000'", &cfg));
    CHECK(cfg.has_size && cfg.columns == 93 && cfg.rows == 27);
    CHECK(cfg.has_title && !strcmp(cfg.title, "中文"));
    CHECK(!strcmp(cfg.family, "Test Font") && cfg.pixels == 20);
    CHECK(cfg.has_foreground && cfg.foreground == 0xabcdef && cfg.has_background && !cfg.background);
    const char *bad[] = {"[main", "[main]\ntitle=7", "[main]\ntitle=\"a\\u0000b\"",
        "[main]\ninitial-window-size-chars='999999999999x30'",
        "[main]\ninitial-window-size-chars='0x30'", "[main]\nfont='A:pixelsize=120'",
        "[colors]\nbackground='GG1122'", "[main]\nunknown=1", "[unsupported]"};
    for (size_t i = 0; i < sizeof(bad)/sizeof(bad[0]); ++i) {
        CHECK(!config_read_text(bad[i], &cfg));
        CHECK(cfg.columns == 93 && cfg.foreground == 0xabcdef);
    }
    CHECK(config_read_text("[main]\nfont='monospace:pixelsize=18'", &cfg));
    CHECK(cfg.pixels == 18);
#ifdef _WIN32
#define FILE_NAME(s) L##s
#else
#define FILE_NAME(s) s
#endif
    CHECK(config_script(FILE_NAME("window.js"), &cfg));
    CHECK(cfg.columns == 93 && cfg.rows == 27 && cfg.pixels == 18);
    CHECK(cfg.background == 0x123456 && !strcmp(cfg.title, "Termole configuration test"));
    CHECK(!config_script(FILE_NAME("modules-nul.js"), &cfg));
    CHECK(!config_script(FILE_NAME("modules-dynamic-nul.js"), &cfg));
    CHECK(!config_script(FILE_NAME("modules-missing.js"), &cfg));
#ifdef _WIN32
    CHECK(config_script(FILE_NAME("modules-case.js"), &cfg));
#endif
    CHECK(!config_script(FILE_NAME("invalid-config.js"), &cfg));
    CHECK(!strcmp(cfg.title, "Termole configuration test"));
    CHECK(!config_script(FILE_NAME("timeout-config.js"), &cfg));
    return 0;
}
