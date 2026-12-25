#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#ifdef _WIN32
#include <wchar.h>
typedef wchar_t config_char;
#else
typedef char config_char;
#endif

typedef struct {
    char title[1024], family[256], shell[4096];
    uint16_t columns, rows;
    unsigned pixels;
    uint32_t foreground, background;
    bool file_loaded;
    bool has_title, has_size, has_foreground, has_background;
} startup_config;

bool config_read(FILE *file, startup_config *out);
bool config_load(const config_char *path, startup_config *out);
bool config_assign(startup_config *c, const char *section, const char *key, const char *s);
bool config_script(const config_char *path, startup_config *out);
bool config_prepare(const config_char *path, const config_char *script,
                    const startup_config *previous, startup_config *next);
bool config_read_text(const char *text, startup_config *out);
