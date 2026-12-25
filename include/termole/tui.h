#pragma once
#include <termole/core.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct tui_program tui_program;
#ifdef _WIN32
typedef wchar_t tui_char;
#else
typedef char tui_char;
#endif
typedef struct {
    const tui_char *path;
    const tui_char *const *args;
    int count;
    bool pipe_io, pipe_error;
} tui_options;

tui_program *tui_open(const tui_options *opts, termole_vt *vt, int columns, int rows);
void tui_close(tui_program *app);
void tui_key(tui_program *app, const char *data, size_t size);
void tui_mouse(tui_program *app, const char *type, int x, int y);
void tui_resize(tui_program *app, int columns, int rows);
bool tui_poll(tui_program *app, int *exit_code);
uint64_t tui_revision(const tui_program *app);
int termole_text_width(const char *bytes, size_t size);
#ifdef __cplusplus
}
#endif
