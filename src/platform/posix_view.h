#pragma once
#include <termole/core.h>
#include <termole/tui.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct posix_view posix_view;
posix_view *posix_open(char **args, int count, unsigned short cols, unsigned short rows,
                       bool pipe_io, bool pipe_error, const tui_options *tui);
void posix_mouse(posix_view *view, const char *type, int x, int y);
void posix_close(posix_view *view);
bool posix_send(posix_view *view, const char *bytes, size_t size);
bool posix_resize(posix_view *view, unsigned short cols, unsigned short rows);
bool posix_running(posix_view *view);
int posix_wait(posix_view *view);
termole_modes posix_modes(posix_view *view);
/* The frame is borrowed until the next refresh or close. */
bool posix_refresh(posix_view *view, termole_frame *frame);
#ifdef __cplusplus
}
#endif
